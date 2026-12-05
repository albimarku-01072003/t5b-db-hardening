import json
import os
import ssl
import sys
import psycopg2
import pymysql

REQUIRE_TLS = os.getenv("REQUIRE_TLS", "false").lower() == "true"
DB_USER = os.getenv("DB_USER", "benchuser")
DB_PASS = os.getenv("DB_PASS", "SynthLabPass_2026!")
DB_NAME = os.getenv("DB_NAME", "benchdb")

report = {"require_tls": REQUIRE_TLS, "databases": {}}

def test_postgres():
    res = {"passed": False, "steps": {}, "tls_active": False}
    try:
        sslmode = "require" if REQUIRE_TLS else "disable"
        conn = psycopg2.connect(
            host="postgres-svc", port=5432, user=DB_USER, password=DB_PASS,
            dbname=DB_NAME, sslmode=sslmode, connect_timeout=10
        )
        res["steps"]["connect_auth"] = "PASS"
        cur = conn.cursor()

        cur.execute("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid();")
        row = cur.fetchone()
        res["tls_active"] = bool(row and row[0])
        res["steps"]["tls_check"] = "PASS" if (not REQUIRE_TLS or res["tls_active"]) else "FAIL"

        cur.execute("DROP TABLE IF EXISTS func_test_orders;")
        cur.execute("""
            CREATE TABLE func_test_orders (
                id SERIAL PRIMARY KEY,
                item VARCHAR(64) NOT NULL,
                qty INT NOT NULL
            );
        """)
        cur.execute("CREATE INDEX idx_func_item ON func_test_orders(item);")
        conn.commit()
        res["steps"]["ddl_create_index"] = "PASS"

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
        cur.execute("DROP TABLE func_test_orders;")
        conn.commit()
        res["steps"]["crud_and_rollback"] = "PASS"
        res["steps"]["ddl_cleanup"] = "PASS"

        cur.close()
        conn.close()
        res["passed"] = all(v == "PASS" for v in res["steps"].values())
    except Exception as e:
        res["error"] = str(e).strip()
    return res

def test_mysql():
    res = {"passed": False, "steps": {}, "tls_active": False}
    try:
        kwargs = dict(
            host="mysql-svc", port=3306, user=DB_USER, password=DB_PASS,
            database=DB_NAME, connect_timeout=10, autocommit=False
        )
        if REQUIRE_TLS:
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

        cur.execute("DROP TABLE IF EXISTS func_test_orders;")
        cur.execute("""
            CREATE TABLE func_test_orders (
                id INT AUTO_INCREMENT PRIMARY KEY,
                item VARCHAR(64) NOT NULL,
                qty INT NOT NULL
            ) ENGINE=InnoDB;
        """)
        cur.execute("CREATE INDEX idx_func_item ON func_test_orders(item);")
        conn.commit()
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
        cur.execute("DROP TABLE func_test_orders;")
        conn.commit()
        res["steps"]["crud_and_rollback"] = "PASS"
        res["steps"]["ddl_cleanup"] = "PASS"

        cur.close()
        conn.close()
        res["passed"] = all(v == "PASS" for v in res["steps"].values())
    except Exception as e:
        res["error"] = str(e).strip()
    return res

report["databases"]["PostgreSQL"] = test_postgres()
report["databases"]["MySQL"] = test_mysql()
print(json.dumps(report, indent=2))
sys.exit(0 if all(d["passed"] for d in report["databases"].values()) else 1)
