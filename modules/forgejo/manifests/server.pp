# Forgejo server, running as $user (default: git)
#
# Binary is downloaded from codeberg with pinned sha256 and copied into /usr/local/bin/forgejo.
# (copied, not symlinked - forgejo writes its own path into ~git/.ssh/authorized_keys
# so it has to stay stable across upgrades)
#
# Secrets (SECRET_KEY, INTERNAL_TOKEN, JWT_SECRET, LFS_JWT_SECRET) are generated once on the host
# into ${config_dir}/secrets and referenced from app.ini via *_URI so app.ini can be fully managed
# and read-only for forgejo. Back them up! SECRET_KEY encrypts stuff (2FA etc.) in the DB.
# To restore/pin them, pass them in $secrets: { secret_key => '...', internal_token => '...', ... }
#
# Any app.ini setting can be overridden/added via $settings:
#   forgejo::server::settings:
#     mailer:
#       ENABLED: true
#       PROTOCOL: sendmail
#     server:
#       OFFLINE_MODE: false
# '' section is the top level (APP_NAME etc.); setting value to ~ (undef) removes the key
#
# Runners can be registered via $runners (see forgejo::runner_registration):
#   forgejo::server::runners:
#     build1:
#       secret: <40 hex chars, `openssl rand -hex 20`>
class forgejo::server (
    String $domain = $facts['networking']['fqdn'],
    String $root_url = "https://${domain}/",
    String $app_name = 'Forgejo',
    String $http_addr = '127.0.0.1',
    Integer $http_port = 3000,
    String $ssh_domain = $domain,
    Integer $ssh_port = 22,
    # use builtin SSH server instead of system sshd
    Boolean $start_ssh_server = false,
    Integer $ssh_listen_port = 2222,
    Enum['sqlite3','postgres','mysql'] $db_type = 'sqlite3',
    String $db_host = '127.0.0.1:5432',
    String $db_name = 'forgejo',
    String $db_user = 'forgejo',
    Optional[String] $db_password = undef,
    String $db_ssl_mode = 'disable',
    Boolean $disable_registration = true,
    Boolean $actions_enabled = true,
    Boolean $lfs = true,
    String $user = 'git',
    String $group = 'git',
    String $home = '/home/git',
    # data (repos, db, lfs, logs) lives in git user's home by default
    String $work_path = $home,
    String $config_dir = '/etc/forgejo',
    Boolean $manage_user = true,
    Boolean $manage_workdir = true,
    Hash[Enum['secret_key','internal_token','jwt_secret','lfs_jwt_secret'], String[1]] $secrets = {},
    Hash $settings = {},
    Hash $runners = {},
    # create initial admin (only if instance has no admin yet), random password
    # gets saved to ${config_dir}/initial-admin-password (root-only), must be changed on first login
    Optional[String[1]] $admin_user = undef,
    Optional[String[1]] $admin_email = undef,
) {
    # remember to change checksums too!
    $version = '17.0.2'
    $checksums = {
        'amd64' => '760cf8c6da9fb344908eebd1ebf920b79620fce6ebb22efa8f8c1e483652c1ee',
        'arm64' => '3ff8d0dadec454b1a19b1a52aded435bb6ade3a3c7a0a60e023e6b4cacf080ed',
    }
    $arch = $facts['os']['architecture'] ? {
        'aarch64' => 'arm64',
        'x86_64'  => 'amd64',
        default   => $facts['os']['architecture'],
    }
    unless $arch in $checksums {
        fail("forgejo: unsupported architecture ${arch}")
    }
    $bin = '/usr/local/bin/forgejo'
    $secrets_dir = "${config_dir}/secrets"

    stdlib::ensure_packages(['git'])

    if $manage_user {
        group { $group:
            system => true,
        }
        user { $user:
            system     => true,
            comment    => 'Forgejo',
            home       => $home,
            managehome => true,
            # needs real shell, sshd runs forgejo serv via authorized_keys command=
            shell      => '/bin/bash',
            gid        => $group,
            require    => Group[$group],
        }
    }
    if $manage_workdir {
        file { $work_path:
            ensure => directory,
            owner  => $user,
            group  => $group,
            mode   => "750",
        }
    }
    file { '/opt/forgejo':
        ensure => directory,
        owner  => root,
        group  => root,
        mode   => "755",
    }
    # root-owned so forgejo can't rewrite its own config
    file { [$config_dir, $secrets_dir]:
        ensure => directory,
        owner  => root,
        group  => $group,
        mode   => "750",
    }

    archive { "/opt/forgejo/forgejo-${version}":
        source          => "https://codeberg.org/forgejo/forgejo/releases/download/v${version}/forgejo-${version}-linux-${arch}",
        checksum        => $checksums[$arch],
        checksum_type   => 'sha256',
        checksum_verify => true,
        extract         => false,
        require         => File['/opt/forgejo'],
    }
    file { $bin:
        ensure         => file,
        source         => "/opt/forgejo/forgejo-${version}",
        checksum       => 'sha256',
        checksum_value => $checksums[$arch],
        mode           => "755",
        owner          => root,
        group          => root,
        backup         => false,
        require        => Archive["/opt/forgejo/forgejo-${version}"],
        notify         => Service['forgejo'],
    }

    $secret_kinds = {
        'secret_key'     => 'SECRET_KEY',
        'internal_token' => 'INTERNAL_TOKEN',
        'jwt_secret'     => 'JWT_SECRET',
        'lfs_jwt_secret' => 'LFS_JWT_SECRET',
    }
    $secret_kinds.each |$file, $kind| {
        if $file in $secrets {
            file { "${secrets_dir}/${file}":
                content   => Sensitive("${secrets[$file]}\n"),
                owner     => root,
                group     => $group,
                mode      => "640",
                show_diff => false,
                notify    => Service['forgejo'],
            }
        } else {
            exec { "forgejo-generate-${file}":
                provider => shell,
                command  => "umask 027; s=\$(${bin} generate secret ${kind}) && [ -n \"\$s\" ] && printf '%s\\n' \"\$s\" > '${secrets_dir}/${file}'",
                creates  => "${secrets_dir}/${file}",
                path     => ['/usr/local/bin', '/usr/bin', '/bin'],
                require  => [File[$bin], File[$secrets_dir]],
            }
            file { "${secrets_dir}/${file}":
                ensure  => file,
                owner   => root,
                group   => $group,
                mode    => "640",
                require => Exec["forgejo-generate-${file}"],
                before  => Service['forgejo'],
            }
        }
    }

    $db_config = $db_type ? {
        'sqlite3' => {
            'DB_TYPE' => 'sqlite3',
            'PATH'    => "${work_path}/data/forgejo.db",
        },
        'postgres' => {
            'DB_TYPE'  => 'postgres',
            'HOST'     => $db_host,
            'NAME'     => $db_name,
            'USER'     => $db_user,
            'PASSWD'   => "`${db_password}`",
            'SSL_MODE' => $db_ssl_mode,
        },
        default => {
            'DB_TYPE' => $db_type,
            'HOST'    => $db_host,
            'NAME'    => $db_name,
            'USER'    => $db_user,
            'PASSWD'  => "`${db_password}`",
        },
    }
    $ssh_config = $start_ssh_server ? {
        true    => { 'START_SSH_SERVER' => true, 'SSH_LISTEN_PORT' => $ssh_listen_port },
        default => { 'START_SSH_SERVER' => false },
    }

    $base_config = {
        '' => {
            'APP_NAME'  => $app_name,
            'RUN_USER'  => $user,
            'RUN_MODE'  => 'prod',
            'WORK_PATH' => $work_path,
        },
        'server' => {
            'PROTOCOL'           => 'http',
            'DOMAIN'             => $domain,
            'ROOT_URL'           => $root_url,
            'HTTP_ADDR'          => $http_addr,
            'HTTP_PORT'          => $http_port,
            'SSH_DOMAIN'         => $ssh_domain,
            'SSH_PORT'           => $ssh_port,
            'DISABLE_SSH'        => false,
            'APP_DATA_PATH'      => "${work_path}/data",
            'LFS_START_SERVER'   => $lfs,
            'LFS_JWT_SECRET_URI' => "file:${secrets_dir}/lfs_jwt_secret",
            'OFFLINE_MODE'       => true,
        } + $ssh_config,
        'database' => $db_config,
        'repository' => {
            'ROOT' => "${work_path}/data/forgejo-repositories",
        },
        'lfs' => {
            'PATH' => "${work_path}/data/lfs",
        },
        'security' => {
            'INSTALL_LOCK'       => true,
            'SECRET_KEY_URI'     => "file:${secrets_dir}/secret_key",
            'INTERNAL_TOKEN_URI' => "file:${secrets_dir}/internal_token",
        },
        'oauth2' => {
            'JWT_SECRET_URI' => "file:${secrets_dir}/jwt_secret",
        },
        'service' => {
            'DISABLE_REGISTRATION' => $disable_registration,
        },
        'log' => {
            'MODE'      => 'console',
            'LEVEL'     => 'Info',
            'ROOT_PATH' => "${work_path}/log",
        },
        'actions' => {
            'ENABLED' => $actions_enabled,
        },
    }
    $config = deep_merge($base_config, $settings)

    file { "${config_dir}/app.ini":
        content => template('forgejo/app.ini.erb'),
        owner   => root,
        group   => $group,
        mode    => "640",
        notify  => Service['forgejo'],
    }

    systemd::service { 'forgejo':
        content => template('forgejo/forgejo.service'),
        notify  => Service['forgejo'],
    }
    service { 'forgejo':
        ensure => running,
        enable => true,
    }

    if $admin_user {
        $admin_mail = pick($admin_email, "${admin_user}@${domain}")
        $admin_pw_file = "${config_dir}/initial-admin-password"
        $fj = "runuser -u ${user} -- env HOME=${home} USER=${user} ${bin} --config '${config_dir}/app.ini' --work-path '${work_path}'"
        # runs as root so output can land in root-only file; whole output is saved
        # ("generated random password is '...'") so nothing is lost if format changes
        exec { 'forgejo-initial-admin':
            provider  => shell,
            command   => "umask 077; out=\$(${fj} admin user create --admin --username '${admin_user}' --email '${admin_mail}' --random-password --must-change-password) && printf '%s\\n' \"\$out\" > '${admin_pw_file}'",
            unless    => "${fj} admin user list --admin | tail -n +2 | grep -q .",
            creates   => $admin_pw_file,
            cwd       => $work_path,
            path      => ['/usr/local/bin', '/usr/bin', '/bin', '/usr/sbin', '/sbin'],
            # on first run DB migrations happen on service start, give it a moment
            tries     => 6,
            try_sleep => 5,
            require   => [Service['forgejo'], File[$config_dir]],
        }
    }

    $runners.each |$name, $params| {
        forgejo::runner_registration { $name:
            * => $params,
        }
    }
}
