#!/usr/bin/env bash
# Starts or stops a throwaway Dovecot for the ICloudMail tests that talk to a real IMAP server.
#
#   scripts/mail-test-server.sh start   # then: export ICLOUD_MAIL_TEST_IMAP=127.0.0.1:11143
#   scripts/mail-test-server.sh stop
#
# It listens on 127.0.0.1 only, without TLS, keeps its mail under a temporary directory and accepts
# any user with the password "test-app-password". Like iCloud it does not offer MOVE or
# SPECIAL-USE, so moves take the copy-then-remove path. Needs dovecot-imapd (apt) or dovecot (brew).
set -euo pipefail

dir="${ICLOUD_MAIL_TEST_DIR:-${TMPDIR:-/tmp}/icloud-mcp-mail-test}"
port="${ICLOUD_MAIL_TEST_PORT:-11143}"
dovecot="$(command -v dovecot || echo /usr/sbin/dovecot)"

stop() {
    if [ -f "$dir/run/master.pid" ]; then
        kill "$(cat "$dir/run/master.pid")" 2>/dev/null || true
        for _ in $(seq 1 50); do
            [ -f "$dir/run/master.pid" ] || break
            sleep 0.1
        done
    fi
}

case "${1:-}" in
start)
    stop
    rm -rf "$dir"
    mkdir -p "$dir/run" "$dir/state" "$dir/mail"
    # Dovecot refuses to run its login process as root, so as root (CI containers) the service
    # users come from the dovecot package and the mail belongs to "nobody".
    if [ "$(id -u)" = 0 ]; then
        internal=dovecot login=dovenull group=dovecot mail_uid="$(id -u nobody)" mail_gid="$(id -g nobody)"
        chown -R "$mail_uid:$mail_gid" "$dir/mail"
        chmod 755 "$dir"
    else
        internal="$(id -un)" login="$internal" group="$(id -gn)" mail_uid="$(id -u)" mail_gid="$(id -g)"
    fi
    cat >"$dir/dovecot.conf" <<CONF
base_dir = $dir/run
state_dir = $dir/state
log_path = $dir/dovecot.log
protocols = imap
listen = 127.0.0.1
ssl = no
disable_plaintext_auth = no
auth_mechanisms = plain login
default_internal_user = $internal
default_internal_group = $group
default_login_user = $login
first_valid_uid = $mail_uid
first_valid_gid = $mail_gid
mail_location = maildir:$dir/mail/%u/Maildir
# What iCloud offers, more or less: UIDPLUS, ESEARCH and LIST-STATUS, but no MOVE or SPECIAL-USE.
imap_capability = IMAP4rev1 SASL-IR LITERAL+ ID ENABLE IDLE NAMESPACE UIDPLUS UNSELECT ESEARCH LIST-STATUS WITHIN CHILDREN
passdb {
  driver = static
  args = password=test-app-password
}
userdb {
  driver = static
  args = uid=$mail_uid gid=$mail_gid home=$dir/mail/%u/home
}
service imap-login {
  chroot =
  inet_listener imap {
    port = $port
  }
  inet_listener imaps {
    port = 0
  }
}
service anvil {
  chroot =
}
service stats {
  unix_listener stats-writer {
    mode = 0666
  }
}
namespace inbox {
  inbox = yes
  separator = /
}
CONF
    "$dovecot" -c "$dir/dovecot.conf"
    for _ in $(seq 1 50); do
        if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
            echo "ICLOUD_MAIL_TEST_IMAP=127.0.0.1:$port"
            echo "ICLOUD_MAIL_TEST_CONFIG=$dir/dovecot.conf"
            exit 0
        fi
        sleep 0.1
    done
    echo "Dovecot did not start; see $dir/dovecot.log" >&2
    cat "$dir/dovecot.log" >&2 || true
    exit 1
    ;;
stop)
    stop
    ;;
*)
    echo "usage: $0 start|stop" >&2
    exit 2
    ;;
esac
