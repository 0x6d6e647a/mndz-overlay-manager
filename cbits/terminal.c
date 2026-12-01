#include <sys/ioctl.h>
#include <unistd.h>

int mndz_stderr_size(int *rows, int *cols)
{
    struct winsize size;
    if (ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == -1 ||
        size.ws_row == 0 || size.ws_col == 0)
        return 0;
    *rows = size.ws_row;
    *cols = size.ws_col;
    return 1;
}
