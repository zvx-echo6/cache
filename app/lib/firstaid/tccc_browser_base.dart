/// Local browser records only. No connection to Cache's backend filesystem.
abstract class TcccBrowserRecords {
  Future<List<String>> ids();
  Future<String?> read(String id);
  Future<void> write(String id, String text);
  Future<void> delete(String id);
}
