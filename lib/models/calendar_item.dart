import 'package:rcj_scoreboard/utils/format.dart';

/// One entry of the signed-in person's schedule: a match, a shift, an
/// interview or anything else with a start.
class CalendarItem {
  const CalendarItem({
    required this.title,
    required this.location,
    required this.start,
    this.end,
    this.url,
  });

  final String title;
  final String location;
  final DateTime start;
  final DateTime? end;

  /// Path on the scoreboard.
  final String? url;

  static CalendarItem? tryParse(Object? json) {
    if (json is! Map) return null;
    final start = DateTime.tryParse('${json['start']}');
    final title = json['title'];
    if (start == null || title is! String || title.isEmpty) return null;
    final location = json['location'];
    final url = json['url'];
    return CalendarItem(
      title: title,
      location: location is String ? location : '',
      start: start,
      end: DateTime.tryParse('${json['end']}'),
      url: url is String ? url : null,
    );
  }

  static const _shownAfterStart = Duration(minutes: 10);

  /// When the notification moves on to the next item: shortly after the start,
  /// so a late referee can still read where to go.
  DateTime get shownUntil {
    final late = start.add(_shownAfterStart);
    final end = this.end;
    return end != null && end.isAfter(start) && end.isBefore(late) ? end : late;
  }

  String get _place => location.isEmpty ? '' : ' · $location';
  String get headline => '${formatWeekdayTime(start)} · $title';
  String get asNext => 'Then ${formatWeekdayTime(start)} · $title$_place';
}

/// What the permanent notification shows from [from] until [until].
typedef NextItemNotice = ({
  DateTime from,
  DateTime until,
  CalendarItem item,
  CalendarItem? then,
});

/// The permanent notification for the time after [now], one notice after the
/// other. An item shows up at most a day ahead, so the phone stays quiet
/// between tournaments.
List<NextItemNotice> planNextItems(List<CalendarItem> items, DateTime now,
    {int limit = 40}) {
  final sorted = [...items]..sort((a, b) => a.start.compareTo(b.start));
  final plan = <NextItemNotice>[];
  var from = now;
  for (final (i, item) in sorted.indexed) {
    if (plan.length == limit) break;
    final until = item.shownUntil;
    final dayBefore = item.start.subtract(const Duration(days: 1));
    if (dayBefore.isAfter(from)) from = dayBefore;
    if (!until.isAfter(from)) continue;
    final next = sorted.elementAtOrNull(i + 1);
    // Shown by weekday, which is only clear within the same week.
    final isNear = next != null &&
        next.start.difference(item.start) < const Duration(days: 6);
    plan.add((
      from: from,
      until: until,
      item: item,
      then: isNear ? next : null,
    ));
    from = until;
  }
  return plan;
}
