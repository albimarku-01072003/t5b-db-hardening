import json
import os
import ssl
import sys
import psycopg2
import pymysql

REQUIRE_TLS = os.getenv("REQUIRE_TLS", "false").lower() == "true"
VERIFY_FULL = os.getenv("VERIFY_FULL", "false").lower() == "true"
CA_CERT_PATH = os.getenv("CA_CERT_PATH", "/tls/cacert.pem")

MIGRATOR_USER = os.getenv("MIGRATOR_USER", "db_migrator")
MIGRATOR_PASS = os.getenv("MIGRATOR_PASS", "SynthMigrator_2026!")
DB_USER = os.getenv("DB_USER", "benchuser")
DB_PASS = os.getenv("DB_PASS", "SynthLabPass_2026!")
DB_NAME = os.getenv("DB_NAME", "benchdb")

report = {"require_tls": REQUIRE_TLS, "verify_full": VERIFY_FULL, "databases": {}}

def test_postgres():
    res = {"passed": False, "steps": {}, "tls_active": False, "negative_tests": {}}
    try:
        if REQUIRE_TLS and VERIFY_FULL and os.path.exists(CA_CERT_PATH):
            ssl_kwargs = {"sslmode": "verify-full", "sslrootcert": CA_CERT_PATH}
        elif REQUIRE_TLS:
            ssl_kwargs = {"sslmode": "require"}
        else:
            ssl_kwargs = {"sslmode": "disable"}

        # 1. Connect as runtime least-privilege user (benchuser)
        conn = psycopg2.connect(
            host="postgres-svc", port=5432, user=DB_USER, password=DB_PASS,
            dbname=DB_NAME, connect_timeout=10, **ssl_kwargs
        )
        res["steps"]["connect_auth"] = "PASS"
        cur = conn.cursor()

        cur.execute("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid();")
        row = cur.fetchone()
        res["tls_active"] = bool(row and row[0])
        res["steps"]["tls_check"] = "PASS" if (not REQUIRE_TLS or res["tls_active"]) else "FAIL"

        # 2. DDL Schema creation (uses db_migrator if separated in hardened, or benchuser in baseline)
        ddl_user = MIGRATOR_USER if (REQUIRE_TLS and VERIFY_FULL) else DB_USER
        ddl_pass = MIGRATOR_PASS if (REQUIRE_TLS and VERIFY_FULL) else DB_PASS
        ddl_conn = psycopg2.connect(
            host="postgres-svc", port=5432, user=ddl_user, password=ddl_pass,
            dbname=DB_NAME, connect_timeout=10, **ssl_kwargs
        )
        ddl_cur = ddl_conn.cursor()
        ddl_cur.execute("DROP TABLE IF EXISTS func_test_orders;")
        ddl_cur.execute("""
            CREATE TABLE func_test_orders (
                id SERIAL PRIMARY KEY,
                item VARCHAR(64) NOT NULL,
                qty INT NOT NULL
            );
        """)
        ddl_cur.execute("CREATE INDEX idx_func_item ON func_test_orders(item);")
        ddl_cur.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON func_test_orders TO benchuser;")
        ddl_cur.execute("GRANT USAGE, SELECT ON SEQUENCE func_test_orders_id_seq TO benchuser;")
        ddl_conn.commit()
        res["steps"]["ddl_create_index"] = "PASS"

        # 3. Runtime CRUD + ACID ROLLBACK as unprivileged benchuser
        cur.execute("INSERT INTO func_test_orders (item, qty) VALUES (%s, %s) RETURNING id;", ("sensor-a", 5))
        oid = cur.fetchone()[0]
        cur.execute("UPDATE func_test_orders SET qty = %s WHERE id = %s;", (12, oid))
        conn.commit()

        cur.execute("INSERT INTO func_test_orders (item, qty) VALUES (%s, %s);", ("rollback-item", 99))
        conn.rollback()

        cur.execute("SELECT COUNT(*), SUM(qty) FROM func_test_orders;")
        cnt, total = cur.fetchone()
        assert cnt == 1 and int(total) == 12, f"Unexpected state cnt={cnt}, total={total}"

        cur.execute("DELETE FROM func_test_orders WHERE id = %s;", (oid,))
        conn.commit()
        res["steps"]["crud_and_rollback"] = "PASS"

        # 4. Negative security tests (when hardened role separation is active)
        if REQUIRE_TLS and VERIFY_FULL:
            try:
                cur.execute("COPY func_test_orders FROM PROGRAM 'id';")
                res["negative_tests"]["block_copy_program"] = "FAIL"
            except Exception:
                conn.rollback()
                res["negative_tests"]["block_copy_program"] = "PASS"

            try:
                cur.execute("CREATE TABLE unauthorized_runtime_ddl (x INT);")
                res["negative_tests"]["block_runtime_ddl"] = "FAIL"
            except Exception:
                conn.rollback()
                res["negative_tests"]["block_runtime_ddl"] = "PASS"

        ddl_cur.execute("DROP TABLE func_test_orders;")
        ddl_conn.commit()
        ddl_cur.close()
        ddl_conn.close()
        res["steps"]["ddl_cleanup"] = "PASS"

        cur.close()
        conn.close()
        neg_ok = all(v == "PASS" for v in res["negative_tests"].values())
        res["passed"] = all(v == "PASS" for v in res["steps"].values()) and neg_ok
    except Exception as e:
        res["error"] = str(e).strip()
    return res

def test_mysql():
    res = {"passed": False, "steps": {}, "tls_active": False, "negative_tests": {}}
    try:
        kwargs = dict(
            host="mysql-svc", port=3306, user=DB_USER, password=DB_PASS,
            database=DB_NAME, connect_timeout=10, autocommit=False
        )
        if REQUIRE_TLS and VERIFY_FULL and os.path.exists(CA_CERT_PATH):
            ctx = ssl.create_default_context(cafile=CA_CERT_PATH)
            ctx.check_hostname = True
            ctx.verify_mode = ssl.CERT_REQUIRED
            kwargs["ssl"] = ctx
        elif REQUIRE_TLS:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            kwargs["ssl"] = ctx

        conn = pymysql.connect(**kwargs)
        res["steps"]["connect_auth"] = "PASS"
        cur = conn.cursor()

        cur.execute("SHOW SESSION STATUS LIKE 'Ssl_cipher';")
        row = cur.fetchone()
        res["tls_active"] = bool(row and row[1])
        res["steps"]["tls_check"] = "PASS" if (not REQUIRE_TLS or res["tls_active"]) else "FAIL"

        ddl_kwargs = dict(kwargs)
        if REQUIRE_TLS and VERIFY_FULL:
            ddl_kwargs["user"] = MIGRATOR_USER
            ddl_kwargs["password"] = MIGRATOR_PASS
        ddl_conn = pymysql.connect(**ddl_kwargs)
        ddl_cur = ddl_conn.cursor()

        ddl_cur.execute("DROP TABLE IF EXISTS func_test_orders;")
        ddl_cur.execute("""
            CREATE TABLE func_test_orders (
                id INT AUTO_INCREMENT PRIMARY KEY,
                item VARCHAR(64) NOT NULL,
                qty INT NOT NULL
            ) ENGINE=InnoDB;
        """)
        ddl_cur.execute("CREATE INDEX idx_func_item ON func_test_orders(item);")
        ddl_conn.commit()
        res["steps"]["ddl_create_index"] = "PASS"

        cur.execute("INSERT INTO func_test_orders (item, qty) VALUES (%s, %s);", ("sensor-a", 5))
        oid = cur.lastrowid
        cur.execute("UPDATE func_test_orders SET qty = %s WHERE id = %s;", (12, oid))
        conn.commit()

        cur.execute("INSERT INTO func_test_orders (item, qty) VALUES (%s, %s);", ("rollback-item", 99))
        conn.rollback()

        cur.execute("SELECT COUNT(*), SUM(qty) FROM func_test_orders;")
        cnt, total = cur.fetchone()
        assert cnt == 1 and int(total) == 12, f"Unexpected state cnt={cnt}, total={total}"

        cur.execute("DELETE FROM func_test_orders WHERE id = %s;", (oid,))
        conn.commit()
        res["steps"]["crud_and_rollback"] = "PASS"

        if REQUIRE_TLS and VERIFY_FULL:
            try:
                cur.execute("CREATE TABLE unauthorized_runtime_ddl (x INT);")
                res["negative_tests"]["block_runtime_ddl"] = "FAIL"
            except Exception:
                conn.rollback()
                res["negative_tests"]["block_runtime_ddl"] = "PASS"

        ddl_cur.execute("DROP TABLE func_test_orders;")
        ddl_conn.commit()
        ddl_cur.close()
        ddl_conn.close()
        res["steps"]["ddl_cleanup"] = "PASS"

        cur.close()
        conn.close()
        neg_ok = all(v == "PASS" for v in res["negative_tests"].values())
        res["passed"] = all(v == "PASS" for v in res["steps"].values()) and neg_ok
    except Exception as e:
        res["error"] = str(e).strip()
    return res

report["databases"]["PostgreSQL"] = test_postgres()
report["databases"]["MySQL"] = test_mysql()
print(json.dumps(report, indent=2))
sys.exit(0 if all(d["passed"] for d in report["databases"].values()) else 1)
