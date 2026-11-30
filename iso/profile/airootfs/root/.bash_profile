#!/bin/bash
# Started by the tty1 autologin. Log the whole session, then launch the
# installer once. Keep the shell and the final screen visible afterwards.
if [[ -t 0 && $(tty) == /dev/tty1 && ! -e /run/installer-attempted ]]; then
	touch /run/installer-attempted
	script -q -e -a /root/archiso-install.log \
		-c /opt/archiso/installer/install.sh
	rc=$?

	printf '\nInstaller session ended with exit code %d.\n' "$rc"
	if [[ -e /run/installer-finished ]]; then
		printf 'Installation finished successfully.\n'
	else
		printf 'Installation did NOT report success. Check the log.\n'
	fi
	printf 'Live log : /root/archiso-install.log\n'
	printf 'Target   : /var/log/archiso-install.log\n'
	printf 'Press Enter to get a shell.\n'
	read -r _
fi
