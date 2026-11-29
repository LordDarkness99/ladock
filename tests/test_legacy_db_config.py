from pathlib import Path

from scripts.legacy_db_config import (
    clear_symfony1_cache,
    disable_local_https_redirects,
    get_legacy_database_name,
    update_codeigniter_config,
    update_symfony1_config,
    update_symfony1_local_security,
    update_symfony1_user_group_compatibility,
)


def test_codeigniter_database_name_and_settings_are_migrated_to_environment(tmp_path: Path):
    service_dir = tmp_path / "individu"
    config_dir = service_dir / "application/config"
    config_dir.mkdir(parents=True)
    database_config = config_dir / "database.php"
    database_config.write_text(
        "<?php\n"
        "$db['default']['hostname'] = 'old-host';\n"
        "$db['default']['hostname'] = '192.168.1.25';\n"
        "$db['default']['username'] = 'old-user';\n"
        "$db['default']['password'] = 'old-password';\n"
        "$db['default']['database'] = 'imunisas_individu';\n"
        "$db['default']['dbdriver'] = 'mysqli';\n",
        encoding="utf-8",
    )
    config_config = config_dir / "config.php"
    config_config.write_text(
        "<?php\n$config['base_url'] = 'https://old.example/individu/';\n",
        encoding="utf-8",
    )

    assert get_legacy_database_name(service_dir) == "imunisas_individu"
    assert update_codeigniter_config(service_dir)
    updated = database_config.read_text(encoding="utf-8")
    assert "getenv('DB_HOST')" in updated
    assert "getenv('DB_USERNAME')" in updated
    assert "getenv('DB_PASSWORD')" in updated
    assert "getenv('DB_DATABASE')" in updated
    assert "192.168.1.25" not in updated
    assert "old-password" not in updated
    assert "getenv('APP_URL')" in config_config.read_text(encoding="utf-8")
    assert not update_codeigniter_config(service_dir)


def test_codeigniter_base_url_uses_gateway_path(tmp_path: Path):
    config_dir = tmp_path / "application/config"
    config_dir.mkdir(parents=True)
    config = config_dir / "config.php"
    config.write_text(
        "<?php\n"
        "$config['base_url'] = 'http://old.example/';\n"
        "$config['index_page'] = '';\n",
        encoding="utf-8",
    )
    database_config = config_dir / "database.php"
    database_config.write_text(
        "<?php\n"
        "$db['default']['hostname'] = 'old-host';\n"
        "$db['default']['username'] = 'old-user';\n"
        "$db['default']['password'] = 'old-password';\n"
        "$db['default']['database'] = 'old-database';\n",
        encoding="utf-8",
    )

    assert update_codeigniter_config(tmp_path)
    assert "getenv('APP_URL')" in config.read_text(encoding="utf-8")


def test_codeigniter3_array_syntax_is_adapted(tmp_path: Path):
    service_dir = tmp_path / "ci3_app"
    config_dir = service_dir / "application/config"
    config_dir.mkdir(parents=True)
    database_config = config_dir / "database.php"
    database_config.write_text(
        "<?php\n"
        "$db['default'] = array(\n"
        "    'dsn'      => '',\n"
        "    'hostname' => '192.168.1.25',\n"
        "    'username' => 'rspmangu_rsparu',\n"
        "    'password' => 'kominfo2017$',\n"
        "    'database' => 'rspmangu_dbrsparu',\n"
        "    'dbdriver' => 'mysqli',\n"
        ");\n",
        encoding="utf-8",
    )
    assert get_legacy_database_name(service_dir) == "rspmangu_dbrsparu"
    assert update_codeigniter_config(service_dir)
    updated = database_config.read_text(encoding="utf-8")
    assert "getenv('DB_HOST')" in updated
    assert "getenv('DB_USERNAME')" in updated
    assert "getenv('DB_PASSWORD')" in updated
    assert "getenv('DB_DATABASE')" in updated
    assert "192.168.1.25" not in updated


def test_symfony1_database_name_and_credentials_are_updated(tmp_path: Path):
    service_dir = tmp_path / "surveylance"
    config_dir = service_dir / "config"
    config_dir.mkdir(parents=True)
    database_config = config_dir / "databases.yml"
    database_config.write_text(
        "dev:\n"
        "  propel:\n"
        "    param:\n"
        "      dsn: mysql:host=old-host;dbname=imunisas_survey\n"
        "      username: old-user\n"
        "      password: old-password\n"
        "all:\n"
        "  propel:\n"
        "    class: sfPropelDatabase\n"
        "    param:\n"
        "      classname: PropelPDO\n"
        "      dsn: mysql:host=old-host;dbname=imunisas_survey\n"
        "      username: old-user\n"
        "      password: old-password\n"
        "      encoding: utf8\n",
        encoding="utf-8",
    )
    env_file = service_dir / ".env"
    env_file.write_text(
        'DB_HOST="ladock_mysql"\n'
        'DB_PORT="3306"\n'
        'DB_DATABASE="surveylance_db"\n'
        'DB_USERNAME="survey user"\n'
        'DB_PASSWORD="pass:/@word"\n',
        encoding="utf-8",
    )

    assert get_legacy_database_name(service_dir) == "imunisas_survey"
    assert update_symfony1_config(database_config, env_file)
    updated = database_config.read_text(encoding="utf-8")
    assert "mysql:host=ladock_mysql;port=3306;dbname=surveylance_db" in updated
    assert "      username: \"survey user\"" in updated
    assert "      password: \"pass:/@word\"" in updated
    assert "old-password" not in updated
    assert not update_symfony1_config(database_config, env_file)


def test_symfony1_local_http_adaptation_updates_only_app_security_files(tmp_path: Path):
    service_dir = tmp_path / "surveylance"
    security_config = service_dir / "apps/backend/config/security.yml"
    security_config.parent.mkdir(parents=True)
    security_config.write_text("default:\n  is_secure: true\n", encoding="utf-8")
    module_config = service_dir / "apps/backend/modules/home/config/security.yml"
    module_config.parent.mkdir(parents=True)
    module_config.write_text("all:\n  is_secure: true\n", encoding="utf-8")
    vendor_config = service_dir / "lib/vendor/symfony/test/security.yml"
    vendor_config.parent.mkdir(parents=True)
    vendor_config.write_text("default:\n  is_secure: true\n", encoding="utf-8")

    assert update_symfony1_local_security(service_dir)
    assert "is_secure: false" in security_config.read_text(encoding="utf-8")
    assert "is_secure: false" in module_config.read_text(encoding="utf-8")
    assert "is_secure: true" in vendor_config.read_text(encoding="utf-8")
    assert not update_symfony1_local_security(service_dir)


def test_symfony1_user_group_accessor_is_added_without_bypassing_login(tmp_path: Path):
    user_class = tmp_path / "apps/backend/lib/myUser.class.php"
    user_class.parent.mkdir(parents=True)
    user_class.write_text(
        "<?php\nclass myUser extends sfBasicSecurityUser\n{\n}\n",
        encoding="utf-8",
    )

    assert update_symfony1_user_group_compatibility(tmp_path)
    updated = user_class.read_text(encoding="utf-8")
    assert "$this->getAttribute('user')" in updated
    assert "method_exists($user, 'getGroupId')" in updated
    assert not update_symfony1_user_group_compatibility(tmp_path)


def test_symfony1_generated_cache_is_cleared_after_local_config_changes(tmp_path: Path):
    cached_config = tmp_path / "cache/backend/dev/config/config_databases.yml.php"
    cached_config.parent.mkdir(parents=True)
    cached_config.write_text("<?php // stale generated config", encoding="utf-8")

    assert clear_symfony1_cache(tmp_path)
    assert not (tmp_path / "cache/backend").exists()
    assert not clear_symfony1_cache(tmp_path)


def test_disables_hardcoded_https_redirect_in_entrypoint(tmp_path: Path):
    index_file = tmp_path / "index.php"
    index_file.write_text(
        "<?php\n"
        "if (empty($_SERVER['HTTPS']) || $_SERVER['HTTPS'] === \"off\") {\n"
        "    $location = 'https://' . $_SERVER['HTTP_HOST'] . $_SERVER['REQUEST_URI'];\n"
        "    header('HTTP/1.1 301 Moved Permanently');\n"
        "    header('Location: ' . $location);\n"
        "    exit;\n"
        "}\n"
        "header('Location: web');\n",
        encoding="utf-8",
    )

    assert disable_local_https_redirects(tmp_path)
    updated = index_file.read_text(encoding="utf-8")
    assert "https://" not in updated
    assert "header('Location: web');" in updated
    assert not disable_local_https_redirects(tmp_path)


def test_laravel4_database_config_uses_literal_values_not_env(tmp_path: Path):
    from scripts.legacy_db_config import update_laravel_config

    service_dir = tmp_path / "laravel4_app"
    config_dir = service_dir / "app/config"
    config_dir.mkdir(parents=True)
    db_file = config_dir / "database.php"
    db_file.write_text(
        "<?php\n"
        "return array(\n"
        "    'connections' => array(\n"
        "        'mysql' => array(\n"
        "            'driver'    => 'mysql',\n"
        "            'host'      => 'localhost',\n"
        "            'database'  => 'old_db',\n"
        "            'username'  => 'old_user',\n"
        "            'password'  => 'old_pass',\n"
        "            'charset'   => 'utf8',\n"
        "        ),\n"
        "    ),\n"
        ");\n",
        encoding="utf-8",
    )
    env_file = service_dir / ".env"
    env_file.write_text(
        'DB_HOST="ladock_mysql"\n'
        'DB_DATABASE="l4_db"\n'
        'DB_USERNAME="l4_user"\n'
        'DB_PASSWORD="l4_password"\n'
        'DB_PORT="3306"\n',
        encoding="utf-8",
    )

    assert update_laravel_config(service_dir, env_file)
    updated = db_file.read_text(encoding="utf-8")
    assert "env(" not in updated
    assert "'host'      => \"ladock_mysql\"" in updated
    assert "'database'  => \"l4_db\"" in updated
    assert "'username'  => \"l4_user\"" in updated
    assert "'password'  => \"l4_password\"" in updated


def test_laravel5_database_config_uses_env_and_handles_nested_arrays(tmp_path: Path):
    from scripts.legacy_db_config import update_laravel_config

    service_dir = tmp_path / "laravel5_app"
    config_dir = service_dir / "config"
    config_dir.mkdir(parents=True)
    db_file = config_dir / "database.php"
    db_file.write_text(
        "<?php\n"
        "return [\n"
        "    'connections' => [\n"
        "        'mysql' => [\n"
        "            'driver' => 'mysql',\n"
        "            'host' => 'localhost',\n"
        "            'port' => '3306',\n"
        "            'database' => 'old_l5_db',\n"
        "            'username' => 'old_l5_user',\n"
        "            'password' => 'old_l5_pass',\n"
        "            'options' => [\n"
        "                PDO::ATTR_EMULATE_PREPARES => true,\n"
        "            ],\n"
        "        ],\n"
        "    ],\n"
        "];\n",
        encoding="utf-8",
    )
    env_file = service_dir / ".env"
    env_file.write_text(
        'DB_HOST="ladock_mysql"\n'
        'DB_DATABASE="l5_db"\n'
        'DB_USERNAME="l5_user"\n'
        'DB_PASSWORD="l5_password"\n'
        'DB_PORT="3306"\n',
        encoding="utf-8",
    )

    assert update_laravel_config(service_dir, env_file)
    updated = db_file.read_text(encoding="utf-8")
    assert "env('DB_HOST', \"ladock_mysql\")" in updated
    assert "env('DB_DATABASE', \"l5_db\")" in updated
    assert "env('DB_USERNAME', \"l5_user\")" in updated
    assert "env('DB_PASSWORD', \"l5_password\")" in updated
    assert "PDO::ATTR_EMULATE_PREPARES" in updated


