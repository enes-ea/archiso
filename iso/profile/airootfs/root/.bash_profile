#!/bin/bash
# Started by the tty1 autologin. Log the whole session, then launch the
# installer once. Leave the shell usable so a failed run does not loop.
if [[ -t 0 && $(tty) == /dev/tty1 && ! -e /run/installer-attempted ]]; then
	touch /run/installer-attempted
	exec script -q -e -a /root/archiso-install.log \
		-c /opt/archiso/installer/install.sh
fi
