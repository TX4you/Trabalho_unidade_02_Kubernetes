from contextlib import contextmanager
import psycopg2
from psycopg2 import extensions, pool

from .entities import Repository

SCHEMA_INIT_LOCK_KEY = 73492101


class PostgresRepository(Repository):
    def __init__(
        self,
        host,
        dbname,
        user,
        password,
        port=5432,
        minconn=1,
        maxconn=5,
        connect_timeout=3,
    ):
        if minconn < 1 or maxconn < minconn:
            raise ValueError("Invalid connection pool bounds")

        self.maxconn = maxconn
        self.pool = pool.ThreadedConnectionPool(
            minconn=minconn,
            maxconn=maxconn,
            host=host,
            port=port,
            dbname=dbname,
            user=user,
            password=password,
            connect_timeout=connect_timeout,
        )
        try:
            self._create_game_table()
        except Exception:
            self.close()
            raise

    @staticmethod
    def _is_connection_error(exc: Exception) -> bool:
        return isinstance(exc, (psycopg2.OperationalError, psycopg2.InterfaceError))

    def _acquire_connection(self):
        attempts = self.maxconn + 1
        for _ in range(attempts):
            conn = self.pool.getconn()
            if conn.closed == 0:
                return conn
            self.pool.putconn(conn, close=True)
        return self.pool.getconn()

    @contextmanager
    def _connection(self):
        conn = self._acquire_connection()
        discard = False
        try:
            yield conn
        except Exception as exc:
            if self._is_connection_error(exc) or conn.closed != 0:
                discard = True
            else:
                try:
                    conn.rollback()
                except psycopg2.Error:
                    discard = True
            raise
        finally:
            if not discard and conn.closed == 0:
                try:
                    if conn.info.transaction_status != extensions.TRANSACTION_STATUS_IDLE:
                        conn.rollback()
                except psycopg2.Error:
                    discard = True
            self.pool.putconn(conn, close=discard or conn.closed != 0)

    def _create_game_table(self):
        with self._connection() as conn:
            with conn.cursor() as cursor:
                cursor.execute("SELECT pg_advisory_xact_lock(%s)", (SCHEMA_INIT_LOCK_KEY,))
                cursor.execute(
                    """
                    CREATE TABLE IF NOT EXISTS game (
                        game_id TEXT PRIMARY KEY,
                        password TEXT,
                        attempts INTEGER
                    )
                    """
                )
            conn.commit()

    def store(self, game_id, data: dict):
        # Escritas nao sao repetidas automaticamente para evitar duplicidade
        # quando o estado transacional apos falha de rede for incerto.
        with self._connection() as conn:
            with conn.cursor() as cursor:
                cursor.execute(
                    """
                    INSERT INTO game (game_id, password, attempts)
                    VALUES (%s, %s, %s)
                    """,
                    (game_id, data["password"], 0),
                )
            conn.commit()

    def retrieve(self, game_id):
        for attempt in range(2):
            try:
                with self._connection() as conn:
                    with conn.cursor() as cursor:
                        cursor.execute(
                            """
                            SELECT game_id, password, attempts
                            FROM game
                            WHERE game_id = %s
                            """,
                            (game_id,),
                        )
                        result = cursor.fetchone()
                    conn.commit()
                if result is None:
                    raise KeyError(f"Game {game_id} not found")
                _, password, attempts = result
                return {"password": password, "attempts": attempts}
            except (psycopg2.OperationalError, psycopg2.InterfaceError):
                if attempt == 1:
                    raise

    def check_health(self, timeout_ms: int = 2000) -> bool:
        for attempt in range(2):
            try:
                with self._connection() as conn:
                    with conn.cursor() as cursor:
                        cursor.execute(
                            "SELECT set_config('statement_timeout', %s, true)",
                            (str(int(timeout_ms)),),
                        )
                        cursor.execute("SELECT 1")
                        cursor.fetchone()
                    conn.commit()
                return True
            except (psycopg2.OperationalError, psycopg2.InterfaceError):
                if attempt == 1:
                    return False
            except (psycopg2.Error, pool.PoolError):
                return False
        return False

    def close(self):
        if getattr(self, "pool", None) is not None:
            self.pool.closeall()
