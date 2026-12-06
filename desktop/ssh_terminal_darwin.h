#ifndef VHTTPD_WORKBENCH_SSH_TERMINAL_H
#define VHTTPD_WORKBENCH_SSH_TERMINAL_H

int vhttpd_ssh_terminal_open(const char *control, const char *host,
                            const char *user, int port, const char *title, int english);
void vhttpd_ssh_terminal_sync(const char *active_control);
void vhttpd_ssh_terminal_close(void);

#endif
