import 'package:flutter_test/flutter_test.dart';
import 'package:powergray/monitor.dart';

void main() {
  test('parses a /api/status reading', () {
    final s = Status({
      'connected': true,
      'metrics': {
        'batterySoc': 79,
        'pvPower': 161,
        'loadPower': 1250,
        'batteryPower': -340,
        'gridPresent': false,
        'invStatus': 'BATTERY MODE · SOLAR',
        'warnings': [
          {'text': 'Low battery', 'key': 'battLow'}
        ],
        'timestamp': '2026-12-08T17:05:43+03:00',
      },
      'events': [
        {'timestamp': '2026-12-08T12:26:45+03:00', 'event': 'clear', 'kind': 'warning', 'key': 'battLow'}
      ],
    });
    expect(s.soc, 79);
    expect(watts(s.load), '1.3 kW');
    expect(watts(s.battery), '-340 W');
    expect(s.gridPresent, false);
    expect(s.warnings, ['Low battery']);
    expect(s.events, hasLength(1));
  });

  test('handles a reading with no metrics (inverter offline)', () {
    final s = Status({'connected': false, 'metrics': null});
    expect(s.soc, isNull);
    expect(watts(s.pv), '--');
    expect(s.mode, 'Inverter not responding');
  });

  test('battery colour bands', () {
    expect(socColor(15), '#F87171');
    expect(socColor(35), '#FBBF24');
    expect(socColor(80), '#4ADE80');
  });
}
