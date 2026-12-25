# Takes an emulated HDA sound card from the real WirePlumber with osu-perf-card, and gives it back:
# alone, and with the launcher.
{ osu-perf }:
{
  name = "osu-perf-card";
  nodes.machine =
    { pkgs, ... }:
    {
      virtualisation.qemu.options = [
        "-audiodev none,id=sound"
        "-device intel-hda"
        "-device hda-output,audiodev=sound"
      ];
      services.pipewire = {
        enable = true;
        alsa.enable = true;
        pulse.enable = true;
      };
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
        linger = true;
        extraGroups = [ "audio" ];
      };
      environment.systemPackages = [
        osu-perf
        osu-perf.card
        pkgs.alsa-utils
        # Plays on the card like osu, and shows who holds it.
        (pkgs.writeShellScriptBin "osu!" ''
          busctl --user status org.freedesktop.ReserveDevice1.Audio0 | grep ^Comm=
          aplay -D plughw:0,0 -f S16_LE -r 44100 -c 2 -d 2 /dev/zero && echo OSU PLAYED
        '')
      ];
    };
  testScript = ''
    ENV = "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus"

    def user(command):
        return f"runuser -u alice -- env {ENV} {command}"

    def opened_by():
        return machine.succeed(
            "for s in /proc/asound/card0/pcm0p/sub*/status; do"
            " pid=$(sed -n 's/^owner_pid *: //p' $s); [ -z \"$pid\" ] || cat /proc/$pid/comm; done"
        ).strip()

    def music_plays(_=None):
        return "pipewire" in opened_by()

    # The parent is a shell, like the launcher.
    def take():
        machine.succeed("rm -f /tmp/taken")
        machine.succeed(user("bash -c 'osu-perf-card take 0 >/tmp/taken 2>&1; true' >/dev/null 2>&1 &"))
        machine.wait_until_succeeds("grep -qx taken /tmp/taken", timeout=10)

    OWNER = user("busctl --user status org.freedesktop.ReserveDevice1.Audio0") + " | grep ^Comm="
    PLAY = user("aplay -q -D plughw:0,0 -f S16_LE -r 48000 -c 2 -d 1 /dev/zero")

    machine.wait_for_unit("multi-user.target")
    print(machine.succeed("cat /proc/asound/cards /proc/asound/pcm"))
    # They start when the first program of a desktop connects.
    machine.wait_for_unit("user@1000.service")
    machine.succeed(user("systemctl --user start pipewire.service wireplumber.service"))
    machine.wait_until_succeeds(OWNER + " | grep wireplumber", timeout=20)
    machine.succeed(user("pw-cat -p --raw --format s16 --rate 48000 --channels 2 /dev/zero >/tmp/music 2>&1 &"))
    with subtest("the music plays on the card"):
        retry(music_plays, 30)
        machine.fail(PLAY)

    with subtest("the helper takes the card, and a crash gives it back"):
        for _ in range(8):
            take()
            machine.wait_until_succeeds(PLAY, timeout=5)
            machine.succeed(OWNER + " | grep osu-perf-card")
            assert opened_by() == "", opened_by()
            machine.succeed("pkill -INT -x osu-perf-card; sleep 0.2; pgrep -x osu-perf-card")
            machine.succeed("pkill -KILL -x osu-perf-card")
            retry(music_plays, 15)
            machine.succeed(OWNER + " | grep wireplumber")

    with subtest("it ends with its parent"):
        take()
        machine.succeed("kill -KILL $(ps -o ppid= -C osu-perf-card)")
        machine.wait_until_fails("pgrep -x osu-perf-card", timeout=5)
        retry(music_plays, 15)

    with subtest("it does not take the card from another helper"):
        take()
        status, out = machine.execute(user("osu-perf-card take 0 2>&1"))
        assert status == 1 and "osu-perf does not give the card away" in out, (status, out)

    with subtest("sample rates and volume"):
        rates = machine.succeed(user("osu-perf-card rates 0 0")).split()
        assert len(rates) == 2 and int(rates[0]) <= 48000 <= int(rates[1]), rates
        print(machine.succeed("amixer -c 0 contents"))
        machine.succeed("amixer -c 0 sset Master 0% on")
        name = machine.succeed(user("osu-perf-card volume 0 -20")).strip()
        shown = machine.succeed("amixer -c 0 sget Master")
        assert name == "Master" and "[-20.00dB]" in shown, (name, shown)
        machine.succeed("amixer -c 0 sset Master 0% off")
        name = machine.succeed(user("osu-perf-card volume 0 -20")).strip()
        assert name == "PCM", name
        assert "[0%]" in machine.succeed("amixer -c 0 sget Master"), "a muted control stays"
        machine.succeed("amixer -c 0 sset Master on")
        machine.succeed("pkill -x osu-perf-card")
        retry(music_plays, 15)

    with subtest("the launcher takes the card for osu, and gives it back"):
        print(machine.succeed("cat /proc/asound/cards"))
        key = machine.succeed("sed -n 's/^ 0 \\[\\([^ ]*\\) *\\].*/\\1/p' /proc/asound/cards").strip()
        for _ in range(3):
            out = machine.succeed(
                "cd /home/alice && "
                + user(f"HOME=/home/alice OSU_PERF_LAUNCHER_DEFAULT_OSU=path OSU_PERF_LAUNCHER_CARD={key},0 osu-perf </dev/null 2>&1")
            )
            print(out)
            assert "Comm=osu-perf-card" in out and "OSU PLAYED" in out and "warning" not in out, out
            machine.wait_until_fails("pgrep -x osu-perf-card", timeout=5)
            retry(music_plays, 15)
            machine.succeed(OWNER + " | grep wireplumber")

    with subtest("without D-Bus it says so"):
        status, out = machine.execute("env -i $(command -v osu-perf-card) take 0 2>&1")
        assert status == 1 and "no D-Bus session" in out, (status, out)
  '';
}
