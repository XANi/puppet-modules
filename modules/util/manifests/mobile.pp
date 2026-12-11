class util::mobile::laptop {
    package {[
              'network-manager',
              'network-manager-gnome',
              # switches xrandr profiles on monitor hotplug (udev + systemd hooks in package).
              # Profiles match screens by EDID so they have to be saved locally on each laptop:
              #   1. undocked, only laptop panel on:   autorandr --save mobile
              #   2. docked, set layout via xrandr/arandr and mark main screen primary
              #      (xrandr --output DP-1-1 --primary), then:  autorandr --save docked
              #   3. check with `autorandr` (lists profiles, marks detected/current)
              # profiles land in ~/.config/autorandr/<name>/; postswitch hook (moves i3
              # workspaces back to their outputs) is deployed by home::config
              'autorandr',
              ]:
                  ensure => installed,
    }
    puppet::lazyfact{'laptop': val => true}
}
