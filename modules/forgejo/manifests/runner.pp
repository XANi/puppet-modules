# Forgejo Actions runner, as $user (default: forgejo-runner) using rootless podman for job containers
#
# Registration is done via `server.connections` in runner config with a shared secret,
# the server side needs matching forgejo::runner_registration (or forgejo::server::runners entry)
# with the same secret. Generate secret with `openssl rand -hex 20`.
#
#   forgejo::runner::instance_url: https://git.example.com/
#   forgejo::runner::secret: <40 hex chars>
#
# Any runner config option can be overridden via $settings (deep-merged), e.g.
#   forgejo::runner::settings:
#     container:
#       network: host
#
# Labels should use fully qualified image names, podman refuses short names when it can't ask.
class forgejo::runner (
    String $instance_url,
    Pattern[/\A[0-9a-f]{40}\z/] $secret,
    Array[String] $labels = [
        'docker:docker://docker.io/library/node:lts-trixie',
        'debian:docker://docker.io/library/node:lts-trixie',
    ],
    Integer $capacity = 1,
    String $connection_name = 'forgejo',
    String $user = 'forgejo-runner',
    String $group = 'forgejo-runner',
    String $home = '/var/lib/forgejo-runner',
    String $config_dir = '/etc/forgejo-runner',
    # subordinate uid/gid range for rootless podman
    # make sure it doesn't overlap anything else in /etc/subuid
    Integer $subid_start = 1000000,
    Integer $subid_count = 65536,
    Boolean $manage_user = true,
    # daily cleanup of old images/containers
    Boolean $prune = true,
    String $prune_older_than = '72h',
    # pasta (rootless podman networking) copies host's IP into the container by default,
    # so containers can't reach services on the host via host's own IP/hostname (connection refused).
    # Give containers a separate address instead. Set to [] to keep podman default.
    Array[String] $pasta_options = ['-a', '10.255.255.2', '-n', '24', '-g', '10.255.255.1'],
    Hash $settings = {},
) {
    # remember to change checksums too!
    $version = '13.2.2'
    $checksums = {
        'amd64' => '6b077ccadc22036ba049cea39b09cfbdc5e5ad6000a38f90c83a19e4fb815543',
        'arm64' => '9122a9f0ce9cc247eeaf11c15b76cb9171c4339fa8c7592180c9f6ba87e453bb',
    }
    $arch = $facts['os']['architecture'] ? {
        'aarch64' => 'arm64',
        'x86_64'  => 'amd64',
        default   => $facts['os']['architecture'],
    }
    unless $arch in $checksums {
        fail("forgejo::runner: unsupported architecture ${arch}")
    }
    $bin = '/usr/local/bin/forgejo-runner'
    $path = ['/usr/local/bin', '/usr/bin', '/bin', '/usr/sbin', '/sbin']
    # run a command as runner user with its systemd --user/podman runtime dir
    $as_user = "runuser -u ${user} -- env XDG_RUNTIME_DIR=/run/user/\$(id -u ${user})"

    stdlib::ensure_packages(['podman', 'uidmap', 'passt', 'dbus-user-session'])

    if $manage_user {
        group { $group:
            system => true,
        }
        user { $user:
            system     => true,
            comment    => 'Forgejo runner',
            home       => $home,
            managehome => true,
            shell      => '/usr/sbin/nologin',
            gid        => $group,
            require    => Group[$group],
        }
    }

    # rootless podman needs subordinate ids, system users don't get them by default
    ['/etc/subuid', '/etc/subgid'].each |$f| {
        if !defined(File[$f]) {
            file { $f:
                ensure => file,
                owner  => root,
                group  => root,
                mode   => "644",
            }
        }
        file_line { "${f}-${user}":
            path    => $f,
            line    => "${user}:${subid_start}:${subid_count}",
            match   => "^${user}:",
            require => File[$f],
            notify  => Exec['forgejo-runner-podman-migrate'],
        }
    }
    exec { 'forgejo-runner-podman-migrate':
        provider    => shell,
        command     => "${as_user} podman system migrate",
        cwd         => $home,
        path        => $path,
        refreshonly => true,
        require     => [User[$user], Package['podman'], Exec['forgejo-runner-podman-socket']],
    }

    # user's systemd instance has to run without login for podman socket
    exec { 'forgejo-runner-linger':
        command => "loginctl enable-linger ${user}",
        creates => "/var/lib/systemd/linger/${user}",
        path    => $path,
        require => User[$user],
    }
    exec { 'forgejo-runner-podman-socket':
        provider  => shell,
        command   => "${as_user} systemctl --user enable --now podman.socket",
        unless    => "${as_user} systemctl --user is-enabled --quiet podman.socket && ${as_user} systemctl --user is-active --quiet podman.socket",
        cwd       => $home,
        path      => $path,
        # user manager might still be starting right after enabling linger
        tries     => 5,
        try_sleep => 3,
        require   => [Exec['forgejo-runner-linger'], Package['podman'], Package['dbus-user-session'], File_line["/etc/subuid-${user}"], File_line["/etc/subgid-${user}"]],
    }

    # per-user podman config; picked up when rootless netns is recreated (no containers running)
    $pasta_toml = $pasta_options.map |$o| { "\"${o}\"" }.join(', ')
    file { ["${home}/.config", "${home}/.config/containers"]:
        ensure  => directory,
        owner   => $user,
        group   => $group,
        mode    => "750",
        require => User[$user],
    }
    file { "${home}/.config/containers/containers.conf":
        ensure  => $pasta_options ? { [] => absent, default => file },
        content => "# managed by puppet (forgejo::runner)\n[network]\npasta_options = [${pasta_toml}]\n",
        owner   => $user,
        group   => $group,
        mode    => "644",
        before  => Service['forgejo-runner'],
    }

    file { '/opt/forgejo-runner':
        ensure => directory,
        owner  => root,
        group  => root,
        mode   => "755",
    }
    archive { "/opt/forgejo-runner/forgejo-runner-${version}":
        source          => "https://code.forgejo.org/forgejo/runner/releases/download/v${version}/forgejo-runner-${version}-linux-${arch}",
        checksum        => $checksums[$arch],
        checksum_type   => 'sha256',
        checksum_verify => true,
        extract         => false,
        require         => File['/opt/forgejo-runner'],
    }
    file { $bin:
        ensure         => file,
        source         => "/opt/forgejo-runner/forgejo-runner-${version}",
        checksum       => 'sha256',
        checksum_value => $checksums[$arch],
        mode           => "755",
        owner          => root,
        group          => root,
        backup         => false,
        require        => Archive["/opt/forgejo-runner/forgejo-runner-${version}"],
        notify         => Service['forgejo-runner'],
    }

    # forgejo derives runner UUID from first 16 chars of the secret (raw bytes as UUID)
    $uuid = regsubst(
        inline_template('<%= @secret[0,16].unpack("H*")[0] %>'),
        '\A(.{8})(.{4})(.{4})(.{4})(.{12})\z',
        '\1-\2-\3-\4-\5',
    )

    $base_config = {
        'log' => {
            'level'     => 'info',
            'job_level' => 'info',
        },
        'runner' => {
            'file'             => "${home}/.runner",
            'capacity'         => $capacity,
            'timeout'          => '3h',
            'shutdown_timeout' => '3h',
            'insecure'         => false,
            'fetch_timeout'    => '30s',
            'fetch_interval'   => '2s',
            'report_interval'  => '1s',
            'labels'           => $labels,
        },
        'cache' => {
            'enabled' => true,
            'dir'     => "${home}/cache",
        },
        'container' => {
            'network'       => '',
            'enable_ipv6'   => false,
            'privileged'    => false,
            'valid_volumes' => [],
            # runner itself talks to podman via DOCKER_HOST (set in the unit), job containers get no socket
            'docker_host'   => '-',
            'force_pull'    => false,
        },
        'host' => {
            'workdir_parent' => "${home}/act",
        },
        'server' => {
            'connections' => {
                $connection_name => {
                    'url'   => $instance_url,
                    'uuid'  => $uuid,
                    'token' => $secret,
                },
            },
        },
    }
    $config = deep_merge($base_config, $settings)

    file { $config_dir:
        ensure => directory,
        owner  => root,
        group  => $group,
        mode   => "750",
    }
    file { "${config_dir}/config.yml":
        content   => Sensitive("# managed by puppet (forgejo::runner)\n${stdlib::to_yaml($config)}"),
        owner     => root,
        group     => $group,
        mode      => "640",
        show_diff => false,
        notify    => Service['forgejo-runner'],
    }

    if $prune {
        cron { 'forgejo-runner-podman-prune':
            user    => $user,
            command => "podman system prune --all --force --filter until=${prune_older_than} >/dev/null",
            hour    => 4,
            minute  => fqdn_rand(59, 'forgejo-runner-prune'),
            require => Exec['forgejo-runner-podman-socket'],
        }
    } else {
        cron { 'forgejo-runner-podman-prune':
            ensure => absent,
            user   => $user,
        }
    }

    systemd::service { 'forgejo-runner':
        content => template('forgejo/forgejo-runner.service'),
        notify  => Service['forgejo-runner'],
    }
    service { 'forgejo-runner':
        ensure  => running,
        enable  => true,
        require => Exec['forgejo-runner-podman-socket'],
    }
}
