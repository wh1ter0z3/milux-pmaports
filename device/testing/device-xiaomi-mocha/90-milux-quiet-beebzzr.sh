#!/bin/sh
# MiLux: postmarketOS's boot vibration (beebzzr in init_2nd.sh) without its "Found force feedback device"
# line on the screen: the real tool moves aside and a wrapper that discards its output takes its place
[ -x /usr/bin/beebzzr ] && [ ! -e /usr/libexec/beebzzr ] || exit 0
mkdir -p /usr/libexec && mv /usr/bin/beebzzr /usr/libexec/beebzzr &&
	printf "#!/bin/sh\nexec /usr/libexec/beebzzr \"\$@\" >/dev/null 2>&1\n" > /usr/bin/beebzzr && chmod 755 /usr/bin/beebzzr
