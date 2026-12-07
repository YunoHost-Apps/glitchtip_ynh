#!/bin/bash

#=================================================
# COMMON VARIABLES AND CUSTOM HELPERS
#=================================================

# Version of Python used by GlitchTip. Debian 12 ships Python 3.11, while
# GlitchTip 7 requires Python >= 3.12, so uv provisions its own interpreter.
glitchtip_python_version="3.14"

# Compute the URL-related shell variables used as __BASE_PATH__ /
# __GLITCHTIP_URL__ / __GLITCHTIP_VERSION__ in conf/.env.
glitchtip_set_url_settings() {
    base_path=""
    if [ "${path:-/}" != "/" ]; then
        base_path="${path%/}"
    fi

    # These shell variables are consumed by the templating helper in
    # glitchtip_write_config as __BASE_PATH__ / __GLITCHTIP_URL__ /
    # __GLITCHTIP_VERSION__. They are derived from YunoHost's own $path,
    # $domain and manifest version, so there is nothing to persist.
    glitchtip_version="$(ynh_app_upstream_version)"
    glitchtip_url="https://${domain}${base_path}"
}

# Run a command as the app user from a given directory. sudo does not reliably
# preserve the (root-owned) temporary working directory of the install script,
# so the cd must happen inside the command running as the app user.
glitchtip_exec_as_app_in() {
    local directory="$1"
    shift
    ynh_exec_as_app bash -c 'cd "$1" || exit 1; shift; exec "$@"' _ "$directory" "$@"
}

glitchtip_ensure_secret_key() {
    local current
    current="$(ynh_app_setting_get --key=secret_key)"
    if [ -z "$current" ]; then
        current="$(ynh_string_random --length=64)"
        ynh_app_setting_set --key=secret_key --value="$current"
    fi
    # Same reason as in glitchtip_set_url_settings: make the value available
    # to the templating helper during this run.
    secret_key="$current"
}

# Install uv in a dedicated virtualenv, kept outside the backend source so it
# survives source upgrades.
glitchtip_install_uv() {
    # Also rebuild the bootstrap environment when it was restored or copied
    # under another app id and its shebangs no longer work.
    if ! "$install_dir/.uv/bin/uv" --version >/dev/null 2>&1; then
        ynh_safe_rm "$install_dir/.uv"
        ynh_exec_as_app env PIP_CACHE_DIR="/tmp/$app-pip-cache" \
            python3 -m venv "$install_dir/.uv"
        ynh_exec_as_app env PIP_CACHE_DIR="/tmp/$app-pip-cache" \
            "$install_dir/.uv/bin/pip" install --upgrade pip uv
        rm -rf "/tmp/$app-pip-cache"
    fi
}

# Install the Python dependencies from uv.lock, using a uv-managed Python
# >= 3.12 (Debian 12 only provides 3.11).
glitchtip_install_python_deps() {
    glitchtip_install_uv

    # Recreate the environment if it was built with another Python version
    # (for example when upgrading from a previous packaging attempt).
    if [ -x "$install_dir/venv/bin/python" ]; then
        local current_python
        current_python="$("$install_dir/venv/bin/python" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
        if [ "$current_python" != "$glitchtip_python_version" ]; then
            ynh_safe_rm "$install_dir/venv"
        fi
    fi

    glitchtip_exec_as_app_in "$install_dir/backend" env \
        HOME="$install_dir" \
        UV_PROJECT_ENVIRONMENT="$install_dir/venv" \
        UV_PYTHON_INSTALL_DIR="$install_dir/.python" \
        UV_CACHE_DIR="/tmp/$app-uv-cache" \
        UV_LINK_MODE=copy \
        UV_PYTHON_DOWNLOADS=automatic \
        "$install_dir/.uv/bin/uv" sync --frozen --no-dev --no-install-project \
        --python "$glitchtip_python_version"
    rm -rf "/tmp/$app-uv-cache"
}

glitchtip_build_frontend() {
    glitchtip_exec_as_app_in "$install_dir/frontend" env \
        HOME="$install_dir" \
        npm_config_cache="/tmp/$app-npm-cache" \
        CYPRESS_INSTALL_BINARY=0 \
        NODE_OPTIONS="--max-old-space-size=2048" \
        npm ci --no-audit --no-fund

    glitchtip_exec_as_app_in "$install_dir/frontend" env \
        HOME="$install_dir" \
        npm_config_cache="/tmp/$app-npm-cache" \
        CYPRESS_INSTALL_BINARY=0 \
        NODE_OPTIONS="--max-old-space-size=2048" \
        npm run build-prod

    if [ ! -d "$install_dir/frontend/dist/glitchtip-frontend/browser" ]; then
        ynh_die "The frontend build did not produce dist/glitchtip-frontend/browser"
    fi

    # GlitchTip expects the frontend build in ./dist, relative to the backend.
    ynh_safe_rm "$install_dir/backend/dist"
    install -d -m 750 -o "$app" -g "$app" "$install_dir/backend/dist"
    cp -a "$install_dir/frontend/dist/glitchtip-frontend/browser/." "$install_dir/backend/dist/"

    # node_modules and the intermediate build are not needed at runtime and
    # would make backups unnecessarily large.
    ynh_safe_rm "$install_dir/frontend/node_modules"
    ynh_safe_rm "$install_dir/frontend/dist"
    rm -rf "/tmp/$app-npm-cache"
}

# Return the system time zone in the IANA format expected by Django.
glitchtip_system_time_zone() {
    local time_zone=""
    if command -v timedatectl >/dev/null 2>&1; then
        time_zone="$(timedatectl show --property=Timezone --value 2>/dev/null)"
    fi
    if [ -z "$time_zone" ] && [ -r /etc/timezone ]; then
        time_zone="$(head -n 1 /etc/timezone)"
    fi
    if [ -z "$time_zone" ] && [ -L /etc/localtime ]; then
        time_zone="$(readlink -f /etc/localtime)"
        time_zone="${time_zone#*/zoneinfo/}"
    fi
    # Never hand Django an invalid zone: it refuses to start.
    if [ -z "$time_zone" ] || [ ! -e "/usr/share/zoneinfo/$time_zone" ]; then
        time_zone="UTC"
    fi
    printf '%s\n' "$time_zone"
}

# Initialize the settings exposed in the config panel. The core exports every
# existing app setting as a shell variable before running the script, so
# ynh_app_setting_set_default preserves values already set (including "false")
# and only initializes the missing ones.
glitchtip_init_settings() {
    ynh_app_setting_set_default --key=instance_name --value=GlitchTip
    ynh_app_setting_set_default --key=enable_user_registration --value=true
    ynh_app_setting_set_default --key=enable_organization_creation --value=false
    ynh_app_setting_set_default --key=retention_days --value=90
    ynh_app_setting_set_default --key=enable_uptime --value=true
    ynh_app_setting_set_default --key=enable_logs --value=true
    ynh_app_setting_set_default --key=enable_mcp --value=false
}

# Write .env from the template. The service loads this file with
# EnvironmentFile=, and management commands are run with the same variables.
# Panel and resource settings are exported as shell variables by the core, and
# glitchtip_set_url_settings / glitchtip_ensure_secret_key populate the URL and
# secret placeholders.
glitchtip_write_config() {
    # Django expects the system time zone. It is not exposed in the config
    # panel: the panel must not let admins diverge from the server.
    time_zone="$(glitchtip_system_time_zone)"

    ynh_config_add --template=".env" --destination="$install_dir/.env"
    chmod 400 "$install_dir/.env"
    chown "$app:$app" "$install_dir/.env"
}

# Install the small Django email backend (see conf/glitchtip_mail.py).
glitchtip_install_mail_backend() {
    install -m 640 -o "$app" -g "$app" \
        "$YNH_APP_BASEDIR/conf/glitchtip_mail.py" \
        "$install_dir/glitchtip_mail.py"
}

# Run a Django management command as the app user, with the same environment
# as the systemd service.
glitchtip_manage() {
    local -a env_args=()
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        key="${line%%=*}"
        value="${line#*=}"
        env_args+=("$key=$value")
    done < "$install_dir/.env"

    glitchtip_exec_as_app_in "$install_dir/backend" env "${env_args[@]}" \
        "$install_dir/venv/bin/python" manage.py "$@"
}

glitchtip_init_database() {
    glitchtip_manage init_database
}

glitchtip_collect_static() {
    glitchtip_manage collectstatic --noinput --clear
}
