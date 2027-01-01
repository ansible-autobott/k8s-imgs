/*
 * nologin: the login shell of every account. sshd refuses a user whose shell does not exist, and the image has no
 * shell; this one only refuses. It never runs for SFTP: ForceCommand internal-sftp serves the session inside sshd.
 */
#include <stdio.h>

int main(void)
{
	fputs("This account is not available.\n", stderr);
	return 1;
}
