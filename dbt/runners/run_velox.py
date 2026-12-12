"""Run dbt on Apache Spark + Gluten/Velox (`--target velox`) against the OneLake Iceberg REST catalog.

Starts a local PySpark 4.1.1 session with the Apache Gluten/Velox nightly bundle configured on
the exact same OneLake Iceberg catalog (`WAREHOUSE_PATH` / `ONELAKE_ENDPOINT` / `ONELAKE_TOKEN`)
and exact same `dbt/models/spark/` Spark SQL as the Sail target, then runs dbt in-process so
dbt-spark's `method: session` picks up the live SparkSession via `getOrCreate()`.

Ported from djouallah/lakehouse_benchmark (`bench/tpch/engines/pyspark_gluten_iceberg.py` and
`bench/tpch/engines/pyspark_iceberg.py`). Key OneLake + Velox details preserved verbatim:
  - Iceberg + hadoop-azure jars resolved onto `spark.driver.extraClassPath` beside the Gluten
    bundle so Gluten's Iceberg offload shares one classloader with Spark/Iceberg.
  - Velox's ABFS connector authenticates via a 1-hour user-delegation SAS (read+list+create+
    write+delete) scoped to the lakehouse directory, passed using account-scoped keys ONLY
    (unscoped `fs.azure.account.auth.type` crashes Velox's native backend at startup).
  - On GitHub Actions Ubuntu runners, symlinks the Ubuntu CA bundle to the CentOS paths
    compiled into the Gluten bundle's libcurl.
  - Session timezone is pinned to `UTC` (matching DuckDB and Sail) and
    `spark.sql.ansi.doubleQuotedIdentifiers = false` (expected by dbt-spark's own macros).

Usage:
    python dbt/runners/run_velox.py run --exclude tag:powerbi
    python dbt/runners/run_velox.py run --select tag:powerbi

Environment contract (same as DuckDB/Sail targets):
    ONELAKE_TOKEN      storage bearer token (https://storage.azure.com/) for Iceberg REST catalog
    WAREHOUSE_PATH     {workspace_id}/{lakehouse_id}
    ONELAKE_ENDPOINT   https://onelake.table.fabric.microsoft.com/iceberg (default)
    FILES_PATH         abfss://{ws}@onelake.dfs.fabric.microsoft.com/{lh}/Files
    ONELAKE_SAS        optional pre-signed user-delegation SAS (otherwise minted via AzureCliCredential)
    process_limit      files turned into fact rows per feed per run (optional)
"""

from __future__ import annotations

import datetime as dt
import hashlib
import os
import re
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

PUBLIC_ONELAKE_ENDPOINT = "https://onelake.table.fabric.microsoft.com/iceberg"
ONELAKE_DFS = "onelake.dfs.fabric.microsoft.com"
CATALOG = "iceberg_catalog"
CATALOG_CACHE_SECONDS = 3600
REPO = Path(__file__).resolve().parents[2]

# Pinned as a pair to Spark 4.1.1 (what the Gluten nightly bundle is built and tested against).
PACKAGES = (
    "org.apache.iceberg:iceberg-spark-runtime-4.1_2.13:1.12.0,"
    "org.apache.hadoop:hadoop-azure:3.4.2"
)

GLUTEN_NIGHTLY = "https://nightlies.apache.org/gluten/nightly-release-jdk17/"
GLUTEN_JAR = re.compile(
    r"gluten-velox-bundle-spark4\.1_2\.13-linux_amd64-(\d+)\.(\d+)\.(\d+)-SNAPSHOT\.jar"
)

HEAP = os.environ.get("VELOX_HEAP", "3g")
OFF_HEAP = os.environ.get("VELOX_OFF_HEAP", "9g")
MEM_CACHE_SIZE = "1GB"
SSD_CACHE_FREE_FRACTION = 0.5
SSD_CACHE_MIN_GIB = 8
SAS_LIFETIME = dt.timedelta(hours=1)

CENTOS_CA_PATHS = (
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
)
UBUNTU_CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"


def gluten_jar_url(listing: str) -> str:
    versions = {
        tuple(int(x) for x in m.groups()): m.group(0)
        for m in GLUTEN_JAR.finditer(listing)
    }
    if not versions:
        raise RuntimeError(f"no Spark 4.1 amd64 Gluten bundle in {GLUTEN_NIGHTLY}")
    return GLUTEN_NIGHTLY + versions[max(versions)]


def fetch_gluten_jar() -> Path:
    with urllib.request.urlopen(GLUTEN_NIGHTLY, timeout=60) as listing:
        url = gluten_jar_url(listing.read().decode("utf-8"))
    cache_dir = Path(os.environ.get("GLUTEN_CACHE_DIR", os.environ.get("RUNNER_TEMP", "/tmp")))
    cache_dir.mkdir(parents=True, exist_ok=True)
    target = cache_dir / Path(url).name
    if not target.exists():
        tmp = target.with_suffix(".tmp")
        urllib.request.urlretrieve(url, tmp)
        tmp.replace(target)
    digest = hashlib.sha256(target.read_bytes()).hexdigest()
    print(f"  gluten bundle {target.name} sha256 {digest[:16]}")
    return target


def fetch_packages() -> Path:
    import pyspark

    target = Path(os.environ.get("RUNNER_TEMP", "/tmp")) / "gluten-classpath"
    target.mkdir(parents=True, exist_ok=True)
    ivy = next((Path(pyspark.__file__).parent / "jars").glob("ivy-*.jar"))
    for coordinate in PACKAGES.split(","):
        group, artifact, version = coordinate.split(":")
        subprocess.run(
            [
                "java",
                "-jar",
                str(ivy),
                "-dependency",
                group,
                artifact,
                version,
                "-confs",
                "default",
                "-retrieve",
                f"{target}/[artifact]-[revision](-[classifier]).[ext]",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    jars = sorted(target.glob("*.jar"))
    print(f"  {len(jars)} Iceberg/ABFS jars on the app classpath beside Gluten")
    return target


def link_ca_bundle() -> None:
    """Give Velox's CentOS-built libcurl the Ubuntu CA bundle on GitHub Actions runners."""
    if not os.environ.get("GITHUB_ACTIONS"):
        return
    for path in CENTOS_CA_PATHS:
        if not Path(path).exists():
            subprocess.run(["sudo", "mkdir", "-p", str(Path(path).parent)], check=True)
            subprocess.run(["sudo", "ln", "-sf", UBUNTU_CA_BUNDLE, path], check=True)


def mint_onelake_sas(workspace_id: str, lakehouse_id: str) -> str:
    """Sign a 1-hour read+list+create+write+delete user-delegation SAS on the lakehouse."""
    preset = os.environ.get("ONELAKE_SAS", "").strip()
    if preset:
        return preset

    from azure.identity import AzureCliCredential
    from azure.storage.filedatalake import (
        DataLakeServiceClient,
        DirectorySasPermissions,
        generate_directory_sas,
    )

    start = dt.datetime.now(dt.UTC) - dt.timedelta(minutes=5)
    expiry = start + SAS_LIFETIME
    service = DataLakeServiceClient(
        f"https://{ONELAKE_DFS}",
        credential=AzureCliCredential(),
    )
    key = service.get_user_delegation_key(start, expiry)
    sas = generate_directory_sas(
        account_name="onelake",
        file_system_name=workspace_id,
        directory_name=lakehouse_id,
        credential=key,
        permission=DirectorySasPermissions(
            read=True, list=True, create=True, write=True, delete=True
        ),
        expiry=expiry,
        start=start,
    )
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::add-mask::{sas}", flush=True)
    print(f"  onelake SAS for Velox and hadoop-azure, valid {SAS_LIFETIME}")
    return sas


def cache_conf() -> dict[str, str]:
    cache_dir = Path(os.environ.get("RUNNER_TEMP", "/tmp")) / "velox-cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    free_gib = shutil.disk_usage(cache_dir).free / 2**30
    ssd_gib = max(SSD_CACHE_MIN_GIB, int(free_gib * SSD_CACHE_FREE_FRACTION))
    print(f"  velox cache {ssd_gib}GB ssd ({free_gib:.0f}GB free) at {cache_dir} + {MEM_CACHE_SIZE} memory")
    prefix = "spark.gluten.sql.columnar.backend.velox"
    return {
        f"{prefix}.cacheEnabled": "true",
        f"{prefix}.memCacheSize": MEM_CACHE_SIZE,
        f"{prefix}.ssdCachePath": str(cache_dir),
        f"{prefix}.ssdCacheSize": f"{ssd_gib}GB",
        f"{prefix}.ssdCacheShards": "4",
        f"{prefix}.loadQuantum": "8MB",
    }


def start_velox_session():
    token = os.environ.get("ONELAKE_TOKEN", "").strip()
    warehouse = os.environ.get("WAREHOUSE_PATH", "").strip()
    endpoint = os.environ.get("ONELAKE_ENDPOINT", PUBLIC_ONELAKE_ENDPOINT).strip().rstrip("/")
    if not token:
        raise SystemExit("ONELAKE_TOKEN is not set")
    if "/" not in warehouse:
        raise SystemExit("WAREHOUSE_PATH must be '{workspace_id}/{lakehouse_id}'")
    workspace_id, lakehouse_id = warehouse.split("/", 1)

    link_ca_bundle()
    os.environ["SPARK_DRIVER_MEMORY"] = HEAP
    gluten_jar = fetch_gluten_jar()
    pkg_dir = fetch_packages()
    sas = mint_onelake_sas(workspace_id, lakehouse_id)

    from pyspark.sql import SparkSession

    prefix = f"spark.sql.catalog.{CATALOG}"
    conf: dict[str, str] = {
        "spark.jars.packages": PACKAGES,
        "spark.driver.extraClassPath": f"{gluten_jar}{os.pathsep}{pkg_dir}/*",
        "spark.plugins": "org.apache.gluten.GlutenPlugin",
        "spark.sql.extensions": "org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions",
        "spark.ui.enabled": "false",
        "spark.ui.showConsoleProgress": "false",
        "spark.sql.shuffle.partitions": "8",
        "spark.sql.adaptive.coalescePartitions.initialPartitionNum": "64",
        "spark.sql.classic.shuffleDependency.fileCleanup.enabled": "true",
        "spark.sql.session.timeZone": "UTC",
        # dbt-spark's own macros expect Spark's default double-quoted string behavior.
        "spark.sql.ansi.doubleQuotedIdentifiers": "false",
        "spark.sql.defaultCatalog": CATALOG,
        # Gluten + Velox native execution config (apache/gluten benchmark settings).
        "spark.gluten.sql.ansiFallback.enabled": "false",
        "spark.memory.offHeap.enabled": "true",
        "spark.memory.offHeap.size": OFF_HEAP,
        "spark.shuffle.manager": "org.apache.spark.shuffle.sort.ColumnarShuffleManager",
        "spark.gluten.sql.columnar.physicalJoinOptimizeEnable": "true",
        "spark.gluten.sql.columnar.physicalJoinOptimizationLevel": "18",
        "spark.sql.optimizer.runtime.bloomFilter.enabled": "true",
        "spark.sql.optimizer.runtime.bloomFilter.applicationSideScanSizeThreshold": "0",
        "spark.gluten.memory.overAcquiredMemoryRatio": "0",
        "spark.driver.extraJavaOptions": "-Dio.netty.tryReflectionSetAccessible=true",
        # OneLake Iceberg REST catalog.
        prefix: "org.apache.iceberg.spark.SparkCatalog",
        f"{prefix}.type": "rest",
        f"{prefix}.uri": endpoint,
        f"{prefix}.warehouse": warehouse,
        f"{prefix}.rest.auth.type": "none",
        f"{prefix}.header.Authorization": f"Bearer {token}",
        f"{prefix}.io-impl": "org.apache.iceberg.hadoop.HadoopFileIO",
        f"{prefix}.cache-enabled": "true",
        f"{prefix}.cache.expiration-interval-ms": str(CATALOG_CACHE_SECONDS * 1000),
        f"{prefix}.io.manifest.cache-enabled": "true",
        f"{prefix}.io.manifest.cache.expiration-interval-ms": str(CATALOG_CACHE_SECONDS * 1000),
        # Account-scoped ABFS SAS keys ONLY (unscoped keys crash Velox's native ABFS init).
        f"spark.hadoop.fs.azure.account.auth.type.{ONELAKE_DFS}": "SAS",
        f"spark.hadoop.fs.azure.sas.fixed.token.{ONELAKE_DFS}": sas,
        "spark.hadoop.fs.azure.readaheadqueue.depth": "4",
        "spark.hadoop.fs.azure.read.request.size": str(8 * 1024 * 1024),
        "spark.hadoop.fs.azure.read.readahead.blocksize": str(8 * 1024 * 1024),
    }
    conf.update(cache_conf())

    builder = SparkSession.builder.master("local[4]").appName("analytics-as-code-velox")
    for k, v in conf.items():
        builder = builder.config(k, v)

    spark = builder.getOrCreate()
    spark.catalog.setCurrentCatalog(CATALOG)
    spark.conf.set("spark.sql.session.timeZone", "UTC")
    spark.conf.set("spark.sql.ansi.doubleQuotedIdentifiers", "false")
    spark.sql("CREATE NAMESPACE IF NOT EXISTS landing")
    spark.sql("CREATE NAMESPACE IF NOT EXISTS mart")

    import pyspark
    print(f"  pyspark {pyspark.__version__} + Gluten/Velox ready (local[4], heap={HEAP}, offHeap={OFF_HEAP})")
    return spark


def shutdown_jvm() -> None:
    from pyspark import SparkContext

    gateway = SparkContext._gateway
    if gateway is not None:
        proc = getattr(gateway, "proc", None)
        gateway.shutdown()
        if proc is not None:
            try:
                proc.stdin.close()
            except Exception:
                pass
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
    SparkContext._gateway = None
    SparkContext._jvm = None


def main(argv: list[str]) -> int:
    if not argv:
        raise SystemExit("usage: python dbt/runners/run_velox.py <dbt args...>")

    spark = start_velox_session()
    try:
        from dbt.cli.main import dbtRunner

        os.chdir(REPO)
        args = [*argv]
        if "--target" not in args and "-t" not in args:
            args += ["--target", "velox"]
        if "--project-dir" not in args:
            args += ["--project-dir", "dbt"]
        if "--profiles-dir" not in args:
            args += ["--profiles-dir", "dbt"]

        res = dbtRunner().invoke(args)
        if res.exception is not None:
            print(res.exception, file=sys.stderr)
        return 0 if res.success else 1
    finally:
        try:
            spark.stop()
        except Exception as exc:
            print(f"warning: spark.stop() failed: {exc}", file=sys.stderr)
        shutdown_jvm()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
