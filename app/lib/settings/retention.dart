/// How long future local deletions are kept. Each deletion stores its deadline
/// once, in UTC, using the clock of the device or Linux host that stores it.
enum DeletedItemRetention {
  week(7),
  month(30),
  quarter(90);

  const DeletedItemRetention(this.days);

  final int days;

  static const preferenceKey = 'deletedItemRetentionDays';
  static const defaultValue = DeletedItemRetention.month;

  static DeletedItemRetention read(Object? value) {
    if (value is int) {
      for (final choice in values) {
        if (choice.days == value) return choice;
      }
    }
    return defaultValue;
  }

  DateTime deadline(DateTime deletedAt) =>
      deletedAt.toUtc().add(Duration(days: days));
}
