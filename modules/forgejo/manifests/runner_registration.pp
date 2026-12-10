# Registers a runner on the Forgejo server side via shared secret
# (`forgejo forgejo-cli actions register`), so no registration token dance is needed.
# Put it on the forgejo server host; the same secret goes to forgejo::runner on the runner host.
#
# Generate secret with `openssl rand -hex 20`. First 16 chars are the runner's ID,
# so changing only the tail rotates the secret of the same runner.
#
# scope: '' for instance-wide runner, 'org' or 'org/repo' otherwise
define forgejo::runner_registration (
    Pattern[/\A[0-9a-f]{40}\z/] $secret,
    String $runner_name = $title,
    String $scope = '',
) {
    include forgejo::server

    $user = $forgejo::server::user
    $group = $forgejo::server::group
    $dir = "${forgejo::server::config_dir}/runners"
    $state_dir = "${forgejo::server::work_path}/puppet-runners"
    $secret_file = "${dir}/${runner_name}.secret"
    $marker = "${state_dir}/${runner_name}.sha256"
    $scope_arg = $scope ? {
        ''      => '',
        default => " --scope '${scope}'",
    }

    if !defined(File[$dir]) {
        file { $dir:
            ensure  => directory,
            owner   => root,
            group   => $group,
            mode    => "750",
            purge   => true,
            recurse => true,
        }
        file { $state_dir:
            ensure => directory,
            owner  => $user,
            group  => $group,
            mode   => "700",
        }
    }
    file { $secret_file:
        # no trailing newline, forgejo-cli doesn't trim --secret-file content
        content   => Sensitive($secret),
        owner     => root,
        group     => $group,
        mode      => "640",
        show_diff => false,
    }
    # register is idempotent, but only run it when the secret changed (or previous attempt failed)
    exec { "forgejo-register-runner-${runner_name}":
        provider    => shell,
        command     => "forgejo --config '${forgejo::server::config_dir}/app.ini' --work-path '${forgejo::server::work_path}' forgejo-cli actions register --name '${runner_name}' --secret-file '${secret_file}'${scope_arg} && sha256sum < '${secret_file}' > '${marker}'",
        unless      => "sha256sum < '${secret_file}' | cmp -s - '${marker}'",
        user        => $user,
        cwd         => $forgejo::server::work_path,
        environment => ["HOME=${forgejo::server::home}", "USER=${user}"],
        path        => ['/usr/local/bin', '/usr/bin', '/bin'],
        logoutput   => true,
        require     => [File[$secret_file], File[$state_dir], Service['forgejo']],
    }
}
