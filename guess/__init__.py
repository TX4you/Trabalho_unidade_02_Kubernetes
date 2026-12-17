from flask import Flask, jsonify
from flask_cors import CORS
from repository import dynamodb, hash, sqlite, postgres
from opentelemetry.instrumentation.flask import FlaskInstrumentor
import pathlib


def create_app(config=None):
    app = Flask(__name__)
    app.config.from_prefixed_env()
    CORS(app)

    app.config.update(config or {})

    FlaskInstrumentor().instrument_app(app)

    if app.config.get('TESTING'):
        app.db = hash.HashRepository()
    else:
        db_type = app.config.get('DB_TYPE', 'dynamodb')
        if db_type == 'sqlite':
            path = "{}/db/database.db".format(pathlib.Path(__file__).parent.parent.absolute())
            app.db = sqlite.SQLiteRepository(app.config.get('DB_PATH', path))
        elif db_type == 'dynamodb':
            db_table_name = app.config.get('DB_TABLE_NAME', 'GameTable')
            app.db = dynamodb.DynamoDBRepository(db_table_name)
        elif db_type == 'postgres':
            try:
                app.db = postgres.PostgresRepository(
                    host=app.config.get('DB_HOST'),
                    port=int(app.config.get('DB_PORT') or 5432),
                    dbname=app.config.get('DB_NAME'),
                    user=app.config.get('DB_USER'),
                    password=app.config.get('DB_PASSWORD'),
                    minconn=int(app.config.get('DB_POOL_MIN') or 1),
                    maxconn=int(app.config.get('DB_POOL_MAX') or 5),
                    connect_timeout=int(app.config.get('DB_CONNECT_TIMEOUT') or 3),
                )
            except Exception as e:
                app.logger.error("Error connecting to PostgreSQL database: %s", type(e).__name__)
                raise RuntimeError("Failed to initialize PostgreSQL repository") from None

    from .game_routes import game_bp
    app.register_blueprint(game_bp)

    @app.route('/health', methods=['GET'])
    def health():
        return jsonify({'status': 'ok'})

    @app.route('/health/live', methods=['GET'])
    def health_live():
        return jsonify({'status': 'alive'})

    @app.route('/health/ready', methods=['GET'])
    def health_ready():
        if hasattr(app.db, 'check_health'):
            if not app.db.check_health():
                return jsonify({'status': 'not_ready'}), 503
        return jsonify({'status': 'ready'})

    return app
