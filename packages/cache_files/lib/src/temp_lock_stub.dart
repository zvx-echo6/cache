int? tryLock(String path, {bool shared = false}) =>
    throw UnsupportedError('Native temporary files are unavailable');
void unlock(int fd) {}
bool processGone(int pid) => false;
int userId() => 0;
