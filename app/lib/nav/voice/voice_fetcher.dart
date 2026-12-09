import 'dart:io';

import '../../browse/zim_download.dart' show CancelToken, ZimDownloader;
import '../../net/fetch.dart' show fetchBytes;
import '../../settings/space.dart' show usableBytesOnDisk;

/// How the voice's files are read from the network. The real one is the app's own fetch code; tests give a fake.
abstract interface class VoiceFetcher {
  /// A small file whole (at most [maxBytes]), through the app's one small-file read ([fetchBytes]: https only, redirects checked,
  /// the app's user agent). Throws a FetchException.
  Future<List<int>> small(Uri url, {required int maxBytes});

  /// A big file into [part], continuing what is already there, checked against [sha256] (a file that does not match is deleted and a
  /// DownloadException with code "checksum" thrown). The resumable downloader the models use ([ZimDownloader]): it checks the free
  /// space ("no_space"), reports progress, and stops at [cancel] keeping what it has ("cancelled").
  Future<void> big({
    required Uri url,
    required File part,
    required String sha256,
    void Function(int done, int total)? onProgress,
    CancelToken? cancel,
  });
}

class NetVoiceFetcher implements VoiceFetcher {
  NetVoiceFetcher({ZimDownloader? downloader}) : _downloader = downloader ?? ZimDownloader(freeSpace: usableBytesOnDisk);

  final ZimDownloader _downloader;

  @override
  Future<List<int>> small(Uri url, {required int maxBytes}) => fetchBytes(url, maxBytes: maxBytes);

  @override
  Future<void> big({
    required Uri url,
    required File part,
    required String sha256,
    void Function(int done, int total)? onProgress,
    CancelToken? cancel,
  }) async {
    await _downloader.download(url: url, part: part, expectedSha256: sha256, onProgress: onProgress, cancel: cancel);
  }
}
