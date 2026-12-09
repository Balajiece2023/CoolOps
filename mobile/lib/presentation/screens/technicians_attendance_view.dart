import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:math' as math;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' as ll;
import 'package:intl/intl.dart';
import '../../core/theme/app_theme.dart';
import '../../core/network/api_client.dart';
import '../providers/app_providers.dart';
import 'technician_live_tracking_screen.dart';

enum AttendanceFilterPeriod { day, month, quarter, halfYear, year }

class TechniciansAttendanceView extends ConsumerStatefulWidget {
  const TechniciansAttendanceView({super.key});

  @override
  ConsumerState<TechniciansAttendanceView> createState() => _TechniciansAttendanceViewState();
}

class _TechniciansAttendanceViewState extends ConsumerState<TechniciansAttendanceView> with SingleTickerProviderStateMixin {
  late TabController _tabController;
  List<Map<String, dynamic>> _technicians = [];
  List<Map<String, dynamic>> _attendanceLogs = [];
  List<Map<String, dynamic>> _consolidatedAttendance = [];
  List<Map<String, dynamic>> _technicianTotals = [];
  Map<String, dynamic>? _attendanceSummary;
  List<Map<String, dynamic>> _liveLocations = [];
  bool _isLoading = true;
  String? _errorMessage;
  DateTime _selectedTimesheetDate = DateTime.now();
  AttendanceFilterPeriod _selectedPeriod = AttendanceFilterPeriod.day;
  String? _selectedFilterTechId;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _loadData();
  }

  ({DateTime start, DateTime end, String label, String shortTitle}) _computePeriodBounds() {
    final anchor = _selectedTimesheetDate;
    final y = anchor.year;
    final m = anchor.month;

    switch (_selectedPeriod) {
      case AttendanceFilterPeriod.day:
        final d = DateTime(y, m, anchor.day);
        return (
          start: d,
          end: d,
          label: 'Day (${DateFormat('dd MMM yyyy').format(d)})',
          shortTitle: DateFormat('EEE, dd MMM yyyy').format(d),
        );
      case AttendanceFilterPeriod.month:
        final start = DateTime(y, m, 1);
        final end = DateTime(y, m + 1, 0);
        return (
          start: start,
          end: end,
          label: '1 Month (${DateFormat('MMM yyyy').format(start)})',
          shortTitle: DateFormat('MMMM yyyy').format(start),
        );
      case AttendanceFilterPeriod.quarter:
        final q = ((m - 1) ~/ 3) + 1;
        final startMonth = (q - 1) * 3 + 1;
        final start = DateTime(y, startMonth, 1);
        final end = DateTime(y, startMonth + 3, 0);
        return (
          start: start,
          end: end,
          label: '1 Quarter (Q$q $y)',
          shortTitle: 'Q$q $y (${DateFormat('MMM').format(start)} – ${DateFormat('MMM').format(end)})',
        );
      case AttendanceFilterPeriod.halfYear:
        final isH1 = m <= 6;
        final startMonth = isH1 ? 1 : 7;
        final start = DateTime(y, startMonth, 1);
        final end = DateTime(y, startMonth + 6, 0);
        final hTag = isH1 ? 'H1 (Jan–Jun)' : 'H2 (Jul–Dec)';
        return (
          start: start,
          end: end,
          label: '6 Months ($hTag $y)',
          shortTitle: '$hTag $y',
        );
      case AttendanceFilterPeriod.year:
        final start = DateTime(y, 1, 1);
        final end = DateTime(y, 12, 31);
        return (
          start: start,
          end: end,
          label: '1 Year ($y)',
          shortTitle: 'Full Year $y (Jan – Dec)',
        );
    }
  }

  List<Map<String, dynamic>> _buildTechnicianTotalsFallback(List<Map<String, dynamic>> consolidated) {
    final Map<String, Map<String, dynamic>> acc = {};
    final Map<String, Set<String>> daysSet = {};

    for (final c in consolidated) {
      final techId = (c['technicianId'] ?? '').toString();
      if (techId.isEmpty) continue;

      if (!acc.containsKey(techId)) {
        acc[techId] = {
          'technicianId': techId,
          'technicianName': c['technicianName'] ?? c['user']?['name'] ?? 'Technician',
          'user': c['user'] ?? {'name': c['technicianName'] ?? 'Technician', 'phone': c['phone'] ?? ''},
          'phone': c['phone'] ?? c['user']?['phone'] ?? '',
          'daysPresentCount': 0,
          'totalSessionsCount': 0,
          'totalMinutes': 0,
          'totalFormatted': '0h 0m',
          'avgMinutesPerDay': 0,
          'avgFormatted': '0h 0m',
          'activeSession': null,
          'isPendingClockOut': false,
          'sessions': <Map<String, dynamic>>[],
        };
        daysSet[techId] = <String>{};
      }

      final entry = acc[techId]!;
      final dateStr = (c['date'] ?? '').toString();
      if (dateStr.isNotEmpty) daysSet[techId]!.add(dateStr);

      entry['totalMinutes'] = (entry['totalMinutes'] as int) + ((c['totalMinutes'] as num?)?.toInt() ?? 0);
      entry['totalSessionsCount'] = (entry['totalSessionsCount'] as int) + ((c['sessionsCount'] as num?)?.toInt() ?? 0);
      if (c['activeSession'] != null && entry['activeSession'] == null) {
        entry['activeSession'] = c['activeSession'];
      }
      if (c['isPendingClockOut'] == true) {
        entry['isPendingClockOut'] = true;
      }

      final List rawSessions = (c['sessions'] as List?) ?? [];
      final List<Map<String, dynamic>> targetSessions = entry['sessions'] as List<Map<String, dynamic>>;
      for (final s in rawSessions) {
        final copy = Map<String, dynamic>.from(s as Map);
        copy['date'] = dateStr;
        targetSessions.add(copy);
      }
    }

    return acc.values.map((e) {
      final techId = e['technicianId'] as String;
      final days = daysSet[techId]?.length ?? 0;
      final totalMins = e['totalMinutes'] as int;
      final avgMins = days > 0 ? (totalMins / days).round() : 0;
      e['daysPresentCount'] = days;
      e['totalFormatted'] = '${totalMins ~/ 60}h ${totalMins % 60}m';
      e['avgMinutesPerDay'] = avgMins;
      e['avgFormatted'] = '${avgMins ~/ 60}h ${avgMins % 60}m';
      return e;
    }).toList();
  }

  Future<void> _loadData() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final repo = ref.read(apiRepositoryProvider);
      final techs = await repo.getAllTechnicians();
      final bounds = _computePeriodBounds();
      final startStr = DateFormat('yyyy-MM-dd').format(bounds.start);
      final endStr = DateFormat('yyyy-MM-dd').format(bounds.end);
      final report = await repo.getAttendanceReport(
        startDate: startStr,
        endDate: endStr,
        technicianId: _selectedFilterTechId,
      );
      final locations = await repo.getLiveTechnicianLocations();

      final logs = (report['logs'] as List?)?.map((e) => e as Map<String, dynamic>).toList() ?? [];
      final consolidated = (report['consolidated'] as List?)?.map((e) => e as Map<String, dynamic>).toList() ?? [];
      final rawTotals = report['technicianTotals'] as List?;
      final totals = rawTotals != null
          ? rawTotals.map((e) => e as Map<String, dynamic>).toList()
          : _buildTechnicianTotalsFallback(consolidated);
      final summary = report['summary'] as Map<String, dynamic>?;

      setState(() {
        _technicians = techs;
        _attendanceLogs = logs;
        _consolidatedAttendance = consolidated;
        _technicianTotals = totals;
        _attendanceSummary = summary;
        _liveLocations = locations;
        _isLoading = false;
      });
    } catch (e) {
      setState(() {
        _errorMessage = e.toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _loadAttendanceForCurrentFilter() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final repo = ref.read(apiRepositoryProvider);
      final bounds = _computePeriodBounds();
      final startStr = DateFormat('yyyy-MM-dd').format(bounds.start);
      final endStr = DateFormat('yyyy-MM-dd').format(bounds.end);
      final report = await repo.getAttendanceReport(
        startDate: startStr,
        endDate: endStr,
        technicianId: _selectedFilterTechId,
      );

      final logs = (report['logs'] as List?)?.map((e) => e as Map<String, dynamic>).toList() ?? [];
      final consolidated = (report['consolidated'] as List?)?.map((e) => e as Map<String, dynamic>).toList() ?? [];
      final rawTotals = report['technicianTotals'] as List?;
      final totals = rawTotals != null
          ? rawTotals.map((e) => e as Map<String, dynamic>).toList()
          : _buildTechnicianTotalsFallback(consolidated);
      final summary = report['summary'] as Map<String, dynamic>?;

      setState(() {
        _attendanceLogs = logs;
        _consolidatedAttendance = consolidated;
        _technicianTotals = totals;
        _attendanceSummary = summary;
        _isLoading = false;
      });
    } catch (e) {
      setState(() {
        _errorMessage = e.toString();
        _isLoading = false;
      });
    }
  }

  void _stepPeriod(int delta) {
    final anchor = _selectedTimesheetDate;
    DateTime next;
    switch (_selectedPeriod) {
      case AttendanceFilterPeriod.day:
        next = anchor.add(Duration(days: delta));
        break;
      case AttendanceFilterPeriod.month:
        next = DateTime(anchor.year, anchor.month + delta, 1);
        break;
      case AttendanceFilterPeriod.quarter:
        next = DateTime(anchor.year, anchor.month + (delta * 3), 1);
        break;
      case AttendanceFilterPeriod.halfYear:
        next = DateTime(anchor.year, anchor.month + (delta * 6), 1);
        break;
      case AttendanceFilterPeriod.year:
        next = DateTime(anchor.year + delta, 1, 1);
        break;
    }
    setState(() {
      _selectedTimesheetDate = next;
    });
    _loadAttendanceForCurrentFilter();
  }

  Future<void> _exportFilteredAttendance(String format) async {
    try {
      final bounds = _computePeriodBounds();
      final startStr = DateFormat('yyyy-MM-dd').format(bounds.start);
      final endStr = DateFormat('yyyy-MM-dd').format(bounds.end);
      final exportUrl = await ref.read(apiRepositoryProvider).getAttendanceExportUrl(
            format: format,
            startDate: startStr,
            endDate: endStr,
            technicianId: _selectedFilterTechId,
            periodLabel: bounds.label,
          );
      final uri = Uri.parse(exportUrl);
      final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!launched) {
        await Clipboard.setData(ClipboardData(text: exportUrl));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Download link copied to clipboard:\n$exportUrl'),
              backgroundColor: AppTheme.accentEmerald,
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Export failed: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  String _formatIsoTime(String? iso) {
    if (iso == null || iso.isEmpty) return 'Active Now';
    try {
      final dt = DateTime.parse(iso).toLocal();
      final hour = dt.hour > 12 ? dt.hour - 12 : (dt.hour == 0 ? 12 : dt.hour);
      final ampm = dt.hour >= 12 ? 'PM' : 'AM';
      final min = dt.minute.toString().padLeft(2, '0');
      return '$hour:$min $ampm';
    } catch (_) {
      return iso;
    }
  }

  String _formatIsoDate(String? iso) {
    if (iso == null || iso.isEmpty) return '';
    try {
      final dt = DateTime.parse(iso).toLocal();
      return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
    } catch (_) {
      return iso;
    }
  }

  void _showAddTechnicianDialog() {
    final nameCtrl = TextEditingController();
    final emailCtrl = TextEditingController();
    final passCtrl = TextEditingController(text: 'Demo@1234');
    final phoneCtrl = TextEditingController();
    final areaCtrl = TextEditingController(text: 'Chennai Central');

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.person_add_outlined, color: AppTheme.primaryBlue),
            SizedBox(width: 8),
            Text('Add Field Technician', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'Full Name *')),
              const SizedBox(height: 10),
              TextField(controller: emailCtrl, keyboardType: TextInputType.emailAddress, decoration: const InputDecoration(labelText: 'Email Address *')),
              const SizedBox(height: 10),
              TextField(controller: phoneCtrl, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'Mobile Number *')),
              const SizedBox(height: 10),
              TextField(controller: passCtrl, decoration: const InputDecoration(labelText: 'Default Password *')),
              const SizedBox(height: 10),
              TextField(controller: areaCtrl, decoration: const InputDecoration(labelText: 'Primary Zone / Area')),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.isEmpty || emailCtrl.text.isEmpty || phoneCtrl.text.isEmpty) {
                ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Please fill mandatory fields')));
                return;
              }

              try {
                await ref.read(apiRepositoryProvider).createTechnician(
                      name: nameCtrl.text.trim(),
                      email: emailCtrl.text.trim(),
                      password: passCtrl.text.trim(),
                      phone: phoneCtrl.text.trim(),
                      serviceAreas: [areaCtrl.text.trim().isNotEmpty ? areaCtrl.text.trim() : 'Chennai Central'],
                    );
                if (ctx.mounted) Navigator.pop(ctx);
                _loadData();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Technician registered successfully!'), backgroundColor: AppTheme.accentEmerald));
                }
              } catch (e) {
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text('Error adding technician: $e'), backgroundColor: Colors.red));
                }
              }
            },
            child: const Text('Add Technician'),
          ),
        ],
      ),
    );
  }

  void _showEditTechnicianDialog(Map<String, dynamic> tech) {
    final user = tech['user'] ?? {};
    final nameCtrl = TextEditingController(text: user['name'] ?? '');
    final phoneCtrl = TextEditingController(text: user['phone'] ?? '');
    final areas = (tech['serviceAreas'] as List?)?.join(', ') ?? 'Chennai Central';
    final areaCtrl = TextEditingController(text: areas);
    final maxJobsCtrl = TextEditingController(text: '${tech['maxDailyJobs'] ?? 4}');

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.edit_note_rounded, color: AppTheme.primaryBlue),
            SizedBox(width: 8),
            Text('Edit Technician', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'Full Name *')),
              const SizedBox(height: 10),
              TextField(controller: phoneCtrl, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'Mobile Number *')),
              const SizedBox(height: 10),
              TextField(controller: areaCtrl, decoration: const InputDecoration(labelText: 'Assigned Zones (comma-separated)')),
              const SizedBox(height: 10),
              TextField(controller: maxJobsCtrl, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Max Daily Jobs Capacity')),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.trim().isEmpty) return;
              try {
                final areaList = areaCtrl.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
                await ref.read(apiRepositoryProvider).updateTechnician(
                      technicianId: tech['id'],
                      name: nameCtrl.text.trim(),
                      phone: phoneCtrl.text.trim(),
                      serviceAreas: areaList.isNotEmpty ? areaList : null,
                      maxDailyJobs: int.tryParse(maxJobsCtrl.text.trim()),
                    );
                if (ctx.mounted) Navigator.pop(ctx);
                _loadData();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Technician details saved!'), backgroundColor: AppTheme.accentEmerald),
                  );
                }
              } catch (e) {
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text('Update failed: $e'), backgroundColor: Colors.red));
                }
              }
            },
            child: const Text('Save Details'),
          ),
        ],
      ),
    );
  }

  void _showDeleteTechnicianDialog(Map<String, dynamic> tech) {
    final user = tech['user'] ?? {};
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.person_remove_outlined, color: AppTheme.accentRose),
            SizedBox(width: 8),
            Text('Deactivate Technician', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          ],
        ),
        content: Text(
          'Are you sure you want to deactivate ${user['name']} (${user['email']})?\n\nThey will be removed from future dispatching and set to inactive.',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.accentRose),
            onPressed: () async {
              try {
                await ref.read(apiRepositoryProvider).deleteTechnician(tech['id']);
                if (ctx.mounted) Navigator.pop(ctx);
                _loadData();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Technician deactivated.')));
                }
              } catch (e) {
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text('Failed: $e'), backgroundColor: Colors.red));
                }
              }
            },
            child: const Text('Deactivate'),
          ),
        ],
      ),
    );
  }

  bool _hasActiveAttendance(dynamic techId) {
    if (techId == null) return false;
    final idStr = techId.toString();
    return _consolidatedAttendance.any((c) => (c['technicianId']?.toString() == idStr) && c['activeSession'] != null);
  }

  void _showAdminClockOutDialog(Map<String, dynamic> tech) {
    final user = tech['user'] ?? {};
    final techName = user['name'] ?? tech['technicianName'] ?? 'Technician';
    final techId = (tech['id'] ?? tech['technicianId'] ?? user['id'] ?? '').toString();

    // Look up active session details for this technician across state
    final matchingCons = _consolidatedAttendance.firstWhere(
      (c) => c['technicianId']?.toString() == techId,
      orElse: () => {},
    );
    final activeShift = tech['activeSession'] ?? matchingCons['activeSession'];
    DateTime shiftClockIn = DateTime.now();
    bool isOverdueShift = false;

    if (activeShift != null && activeShift['clockInAt'] != null) {
      try {
        shiftClockIn = DateTime.parse(activeShift['clockInAt'].toString()).toLocal();
        if (DateTime.now().difference(shiftClockIn).inHours >= 12 || shiftClockIn.day != DateTime.now().day) {
          isOverdueShift = true;
        }
      } catch (_) {}
    } else if (tech['date'] != null) {
      try {
        final d = DateTime.parse(tech['date'].toString()).toLocal();
        if (d.day != DateTime.now().day) {
          shiftClockIn = d;
          isOverdueShift = true;
        }
      } catch (_) {}
    }

    final List<Map<String, dynamic>> presetOptions = [
      {'hours': 8, 'label': '8h Shift', 'sub': DateFormat('hh:mm a').format(shiftClockIn.add(const Duration(hours: 8))), 'time': shiftClockIn.add(const Duration(hours: 8))},
      {'hours': 9, 'label': '9h (1h OT)', 'sub': DateFormat('hh:mm a').format(shiftClockIn.add(const Duration(hours: 9))), 'time': shiftClockIn.add(const Duration(hours: 9))},
      {'hours': 10, 'label': '10h (2h OT)', 'sub': DateFormat('hh:mm a').format(shiftClockIn.add(const Duration(hours: 10))), 'time': shiftClockIn.add(const Duration(hours: 10))},
      {'hours': 11, 'label': '11h (3h OT)', 'sub': DateFormat('hh:mm a').format(shiftClockIn.add(const Duration(hours: 11))), 'time': shiftClockIn.add(const Duration(hours: 11))},
      {'hours': 12, 'label': '12h Full', 'sub': DateFormat('hh:mm a').format(shiftClockIn.add(const Duration(hours: 12))), 'time': shiftClockIn.add(const Duration(hours: 12))},
    ];

    int selectedPreset = isOverdueShift ? 0 : -1; // -1 for custom/now, 0..4 for presets
    bool isNowSelected = !isOverdueShift;
    DateTime selectedClockOutTime = isOverdueShift
        ? shiftClockIn.add(const Duration(hours: 8))
        : DateTime.now();

    final notesCtrl = TextEditingController(
      text: isOverdueShift ? 'Shift closed by Admin' : 'Technician shift ended by Admin',
    );

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final isDark = Theme.of(ctx).brightness == Brightness.dark;

          final durMinsTotal = math.max(1, selectedClockOutTime.difference(shiftClockIn).inMinutes);
          final durHoursDisplay = durMinsTotal ~/ 60;
          final durRemainingMinsDisplay = durMinsTotal % 60;

          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.redAccent.withOpacity(0.12),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.logout_rounded, color: Colors.redAccent, size: 22),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Admin Clock Out & Shift Hours',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      Text(
                        techName,
                        style: const TextStyle(fontSize: 12, color: Color(0xFF64748B), fontWeight: FontWeight.normal),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF332A00) : const Color(0xFFFEFCE8),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.amber.shade600.withOpacity(0.4)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.history_toggle_off_rounded, color: Colors.amber.shade800, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Shift Clock-In: ${DateFormat('EEE, dd MMM at hh:mm a').format(shiftClockIn)}',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: isDark ? Colors.amber.shade200 : Colors.amber.shade900,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Select exact working hours below (8h, 9h, 10h overtime, or custom time). No auto-capping is applied.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: isDark ? const Color(0xFFCBD5E1) : const Color(0xFF78350F),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text('Select Working Hours / Shift End:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (!isOverdueShift)
                        ChoiceChip(
                          label: Text('Now (${DateFormat('hh:mm a').format(DateTime.now())})'),
                          selected: isNowSelected && selectedPreset == -1,
                          selectedColor: AppTheme.primaryBlue.withOpacity(0.15),
                          onSelected: (val) {
                            if (val) {
                              setDialogState(() {
                                isNowSelected = true;
                                selectedPreset = -1;
                                selectedClockOutTime = DateTime.now();
                              });
                            }
                          },
                        ),
                      ...List.generate(presetOptions.length, (idx) {
                        final p = presetOptions[idx];
                        final bool isSelected = selectedPreset == idx;
                        return ChoiceChip(
                          label: Text('${p['label']} (${p['sub']})'),
                          selected: isSelected,
                          selectedColor: AppTheme.primaryBlue.withOpacity(0.15),
                          onSelected: (val) {
                            if (val) {
                              setDialogState(() {
                                selectedPreset = idx;
                                isNowSelected = false;
                                selectedClockOutTime = p['time'] as DateTime;
                              });
                            }
                          },
                        );
                      }),
                      ChoiceChip(
                        label: Text(
                          selectedPreset == -2
                              ? 'Custom: ${DateFormat('hh:mm a').format(selectedClockOutTime)}'
                              : 'Custom Overtime / Exact Time',
                        ),
                        selected: selectedPreset == -2,
                        selectedColor: AppTheme.primaryBlue.withOpacity(0.15),
                        onSelected: (val) async {
                          final pickedTime = await showTimePicker(
                            context: ctx,
                            initialTime: TimeOfDay.fromDateTime(selectedClockOutTime),
                          );
                          if (pickedTime != null) {
                            setDialogState(() {
                              selectedPreset = -2;
                              isNowSelected = false;
                              selectedClockOutTime = DateTime(
                                shiftClockIn.year,
                                shiftClockIn.month,
                                shiftClockIn.day,
                                pickedTime.hour,
                                pickedTime.minute,
                              );
                            });
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Interactive Duration Display Box
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF0F172A) : const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppTheme.primaryBlue.withOpacity(0.3)),
                    ),
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.timer_outlined, size: 16, color: AppTheme.primaryBlue),
                                SizedBox(width: 6),
                                Text('Calculated Work Hours:', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                              ],
                            ),
                            Text(
                              '$durHoursDisplay hrs ${durRemainingMinsDisplay > 0 ? "$durRemainingMinsDisplay mins" : ""}',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: AppTheme.primaryBlue),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.logout, size: 14, color: Colors.redAccent),
                                SizedBox(width: 6),
                                Text('Clock-Out Stamp:', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                              ],
                            ),
                            Text(
                              DateFormat('EEE, dd MMM – hh:mm a').format(selectedClockOutTime),
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Text('Admin Note (Optional):', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  const SizedBox(height: 6),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 2,
                    decoration: InputDecoration(
                      hintText: 'e.g. Worked overtime on AC compressor installation',
                      filled: true,
                      fillColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                ),
                icon: const Icon(Icons.check_circle_outline, size: 18),
                label: Text(
                  'Confirm & Close Shift ($durHoursDisplay h ${durRemainingMinsDisplay > 0 ? "$durRemainingMinsDisplay m" : ""})',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                onPressed: () async {
                  try {
                    final res = await ref.read(apiRepositoryProvider).adminClockOutTechnician(
                          technicianId: techId,
                          clockOutTime: selectedClockOutTime,
                          notes: notesCtrl.text.trim(),
                        );
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _loadData();
                    if (mounted) {
                      final msg = res['message'] ?? 'Technician clocked out successfully!';
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(msg),
                          backgroundColor: AppTheme.accentEmerald,
                          duration: const Duration(seconds: 4),
                        ),
                      );
                    }
                  } catch (e) {
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        SnackBar(
                          content: Text('Clock-out failed: ${ApiClient.formatErrorMessage(e)}'),
                          backgroundColor: Colors.red,
                        ),
                      );
                    }
                  }
                },
              ),
            ],
          );
        },
      ),
    );
  }

  void _showTechnicianReportModal(
    Map<String, dynamic> tech, {
    String? initialStartDate,
    String? initialEndDate,
    String? initialPeriodLabel,
  }) {
    final user = tech['user'] ?? {};
    final techId = (tech['id'] ?? tech['technicianId'] ?? '').toString();

    String? filterStart = initialStartDate;
    String? filterEnd = initialEndDate;
    String filterLabel = initialPeriodLabel ?? 'All History';
    String selectedChip = initialStartDate != null ? 'CUSTOM' : 'ALL';

    Future<Map<String, dynamic>> reportFuture = ref.read(apiRepositoryProvider).getTechnicianReport(
          techId,
          startDate: filterStart,
          endDate: filterEnd,
          periodLabel: filterLabel,
        );

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final isDark = Theme.of(context).brightness == Brightness.dark;

          void applyModalFilter(String key, int? monthsBack, String label) {
            final now = DateTime.now();
            String? s;
            String? e;
            if (key == '1M') {
              s = DateFormat('yyyy-MM-dd').format(DateTime(now.year, now.month, 1));
              e = DateFormat('yyyy-MM-dd').format(DateTime(now.year, now.month + 1, 0));
            } else if (key == 'Q') {
              final q = ((now.month - 1) ~/ 3) + 1;
              final sm = (q - 1) * 3 + 1;
              s = DateFormat('yyyy-MM-dd').format(DateTime(now.year, sm, 1));
              e = DateFormat('yyyy-MM-dd').format(DateTime(now.year, sm + 3, 0));
            } else if (key == '6M') {
              final sm = now.month <= 6 ? 1 : 7;
              s = DateFormat('yyyy-MM-dd').format(DateTime(now.year, sm, 1));
              e = DateFormat('yyyy-MM-dd').format(DateTime(now.year, sm + 6, 0));
            } else if (key == '1Y') {
              s = '${now.year}-01-01';
              e = '${now.year}-12-31';
            }

            setModalState(() {
              selectedChip = key;
              filterStart = s;
              filterEnd = e;
              filterLabel = label;
              reportFuture = ref.read(apiRepositoryProvider).getTechnicianReport(
                    techId,
                    startDate: s,
                    endDate: e,
                    periodLabel: label,
                  );
            });
          }

          return FutureBuilder<Map<String, dynamic>>(
            future: reportFuture,
            builder: (ctx, snapshot) {
              return Container(
                height: MediaQuery.of(ctx).size.height * 0.90,
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF1E293B) : Colors.white,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                ),
                child: Column(
                  children: [
                    // Drag handle & Header
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                      child: Column(
                        children: [
                          Container(
                            width: 40,
                            height: 4,
                            decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
                          ),
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Row(
                                  children: [
                                    CircleAvatar(
                                      radius: 22,
                                      backgroundColor: AppTheme.primaryBlue.withOpacity(0.12),
                                      child: const Icon(Icons.assessment_outlined, color: AppTheme.primaryBlue, size: 22),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            user['name'] ?? tech['technicianName'] ?? 'Technician',
                                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          Text(
                                            '${user['phone'] ?? tech['phone'] ?? ''} • $filterLabel',
                                            style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                            ],
                          ),
                          const SizedBox(height: 10),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final opt in [
                                  ('ALL', null, 'All History'),
                                  ('1M', 1, '1 Month'),
                                  ('Q', 3, '1 Quarter'),
                                  ('6M', 6, '6 Months'),
                                  ('1Y', 12, '1 Year'),
                                ])
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: ChoiceChip(
                                      label: Text(opt.$3, style: const TextStyle(fontSize: 11)),
                                      selected: selectedChip == opt.$1,
                                      visualDensity: VisualDensity.compact,
                                      selectedColor: AppTheme.primaryBlue.withValues(alpha: 0.16),
                                      onSelected: (_) => applyModalFilter(opt.$1, opt.$2, opt.$3),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),

                    Expanded(
                      child: snapshot.connectionState == ConnectionState.waiting
                          ? const Center(child: CircularProgressIndicator())
                          : snapshot.hasError
                              ? Center(child: Text('Error loading report: ${snapshot.error}', style: const TextStyle(color: Colors.red)))
                              : _buildReportDetails(
                                  snapshot.data!,
                                  techId,
                                  startDate: filterStart,
                                  endDate: filterEnd,
                                  periodLabel: filterLabel,
                                ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildReportDetails(
    Map<String, dynamic> data,
    String techId, {
    String? startDate,
    String? endDate,
    String? periodLabel,
  }) {
    final metrics = (data['metrics'] as Map<String, dynamic>?) ?? {};
    final timesheets = (data['timesheetSummary']?['sessions'] as List?) ??
        (data['attendances'] as List?) ??
        (data['timesheets'] as List?) ??
        [];
    final recentJobs = (data['recentJobs'] as List?) ??
        (data['orderHistory'] as List?) ??
        [];
    final invoices = (data['invoices'] as List?) ?? [];

    final totalBookings = metrics['totalJobsAssigned'] ?? metrics['totalBookings'] ?? recentJobs.length;
    final completedJobs = metrics['completedJobs'] ?? 0;
    final loggedHours = metrics['totalTimesheetHours'] ?? metrics['totalHoursWorked'] ?? 0;
    final revenue = metrics['totalRevenueGenerated'] ?? metrics['revenueBilled'] ?? 0;

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              // Key Performance Metric Cards Grid
              Row(
                children: [
                  Expanded(
                    child: _buildMetricTile(
                      label: 'Total Bookings',
                      value: '$totalBookings',
                      icon: Icons.assignment_outlined,
                      color: AppTheme.primaryBlue,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _buildMetricTile(
                      label: 'Completed Jobs',
                      value: '$completedJobs',
                      icon: Icons.check_circle_outline,
                      color: const Color(0xFF16A34A),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: _buildMetricTile(
                      label: 'Logged Hours',
                      value: '${loggedHours}h',
                      icon: Icons.timer_outlined,
                      color: AppTheme.accentTeal,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _buildMetricTile(
                      label: 'Revenue Billed',
                      value: '₹$revenue',
                      icon: Icons.currency_rupee,
                      color: AppTheme.accentAmber,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),

              // Timesheet Shift Breakdown
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('Timesheet Shifts & Clock-in History', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  Text('${timesheets.length} Sessions', style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                ],
              ),
              const SizedBox(height: 10),
              if (timesheets.isEmpty)
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(color: const Color(0xFFF8FAFC), borderRadius: BorderRadius.circular(12)),
                  child: const Text('No clock-in shift intervals recorded for this period.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                )
              else
                ...timesheets.map((s) {
                  final inTime = _formatIsoTime(s['clockInAt']);
                  final outTime = _formatIsoTime(s['clockOutAt']);
                  final date = _formatIsoDate(s['date'] ?? s['clockInAt']);
                  final mins = s['totalMinutes'] ?? 0;
                  final dur = '${(mins / 60).floor()}h ${mins % 60}m';

                  return Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(color: const Color(0xFFEFF6FF), borderRadius: BorderRadius.circular(8)),
                            child: const Icon(Icons.schedule, size: 18, color: AppTheme.primaryBlue),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(date, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                                Text('Clock In: $inTime  •  Out: $outTime', style: const TextStyle(fontSize: 12, color: Color(0xFF475569))),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(color: const Color(0xFFDCFCE7), borderRadius: BorderRadius.circular(6)),
                            child: Text(dur, style: const TextStyle(color: Color(0xFF15803D), fontWeight: FontWeight.bold, fontSize: 11)),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              const SizedBox(height: 24),

              // Recent Service Bookings & Orders History
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('Recent Orders & Bookings History', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  Text('${recentJobs.length} Orders', style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                ],
              ),
              const SizedBox(height: 10),
              if (recentJobs.isEmpty)
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(color: const Color(0xFFF8FAFC), borderRadius: BorderRadius.circular(12)),
                  child: const Text('No recent service bookings found for technician.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                )
              else
                ...recentJobs.take(5).map((job) {
                  final status = job['status'] as String? ?? 'PENDING';
                  final booking = job['booking'] ?? {};
                  final customer = booking['customer'] ?? {};
                  final serviceName = booking['serviceType']?['name'] ?? 'AC Service';

                  return Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(job['jobNumber'] ?? 'JOB', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppTheme.primaryBlue)),
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(4)),
                                      child: Text(status.replaceAll('_', ' '), style: const TextStyle(fontSize: 9, fontWeight: FontWeight.bold)),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text('$serviceName • ${customer['name'] ?? 'Customer'}', style: const TextStyle(fontSize: 12, color: Color(0xFF334155))),
                                Text('Scheduled: ${job['scheduledDate'] ?? ''}', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
            ],
          ),
        ),

        // Download Detailed Report Action Bar
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            border: Border(top: BorderSide(color: Colors.grey.shade200)),
          ),
          child: Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0F172A),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  icon: const Icon(Icons.picture_as_pdf_outlined, color: Colors.redAccent, size: 20),
                  label: const Text('Download Detailed PDF Report', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                  onPressed: () async {
                    try {
                      final pdfUrl = await ref.read(apiRepositoryProvider).getTechnicianReportPdfUrl(
                            techId,
                            startDate: startDate,
                            endDate: endDate,
                            periodLabel: periodLabel,
                          );
                      final uri = Uri.parse(pdfUrl);
                      final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
                      if (!launched) {
                        await Clipboard.setData(ClipboardData(text: pdfUrl));
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('Report link copied to clipboard: $pdfUrl'),
                              backgroundColor: AppTheme.accentEmerald,
                            ),
                          );
                        }
                      }
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Error downloading report: $e'), backgroundColor: Colors.red),
                        );
                      }
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMetricTile({required String label, required String value, required IconData icon, required Color color}) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withOpacity(0.08),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withOpacity(0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(label, style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
              Icon(icon, color: color, size: 18),
            ],
          ),
          const SizedBox(height: 6),
          Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: color)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Technicians & Operations', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        bottom: TabBar(
          controller: _tabController,
          labelColor: AppTheme.primaryBlue,
          unselectedLabelColor: const Color(0xFF64748B),
          indicatorColor: AppTheme.primaryBlue,
          tabs: const [
            Tab(icon: Icon(Icons.people_alt_outlined), text: 'Roster'),
            Tab(icon: Icon(Icons.location_searching_rounded), text: 'Live Radar'),
            Tab(icon: Icon(Icons.timelapse_outlined), text: 'Timesheets'),
          ],
        ),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _loadData),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: AppTheme.primaryBlue,
        icon: const Icon(Icons.add),
        label: const Text('Add Tech'),
        onPressed: _showAddTechnicianDialog,
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _errorMessage != null
              ? Center(child: Text('Error: $_errorMessage', style: const TextStyle(color: Colors.red)))
              : TabBarView(
                  controller: _tabController,
                  children: [
                    _buildTechniciansList(),
                    _buildLiveRadarList(),
                    _buildAttendanceList(),
                  ],
                ),
    );
  }

  Widget _buildTechniciansList() {
    if (_technicians.isEmpty) {
      return const Center(child: Text('No technicians found'));
    }

    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _technicians.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (ctx, i) {
        final tech = _technicians[i];
        final user = tech['user'] ?? {};
        final bool isOnline = tech['isOnline'] == true;
        final bool isActive = user['isActive'] == true;
        final areas = (tech['serviceAreas'] as List?)?.join(', ') ?? 'Chennai';

        return Card(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 22,
                  backgroundColor: isOnline ? const Color(0xFFDCFCE7) : const Color(0xFFF1F5F9),
                  child: Icon(
                    isOnline ? Icons.engineering : Icons.person_outline,
                    color: isOnline ? const Color(0xFF16A34A) : const Color(0xFF64748B),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              user['name'] ?? 'Tech',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: isOnline ? const Color(0xFFDCFCE7) : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              isOnline ? 'ONLINE' : 'OFFLINE',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: isOnline ? const Color(0xFF15803D) : const Color(0xFF64748B),
                              ),
                            ),
                          ),
                          if (!isActive) ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(color: const Color(0xFFFFE4E6), borderRadius: BorderRadius.circular(4)),
                              child: const Text('INACTIVE', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.red)),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text('${user['phone'] ?? ''} • ${user['email'] ?? ''}', style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                      Text('Zones: $areas', style: const TextStyle(fontSize: 11, color: Color(0xFF475569))),
                    ],
                  ),
                ),
                if (isActive) ...[
                  if (isOnline || _hasActiveAttendance(tech['id']))
                    IconButton(
                      icon: const Icon(Icons.logout_rounded, color: Colors.redAccent, size: 20),
                      tooltip: isOnline ? 'Clock Out Technician (Admin)' : 'End Active Shift (Admin)',
                      onPressed: () {
                        final techForDialog = Map<String, dynamic>.from(tech);
                        final matchingCons = _consolidatedAttendance.firstWhere(
                          (c) => c['technicianId']?.toString() == tech['id']?.toString(),
                          orElse: () => {},
                        );
                        techForDialog['activeSession'] = matchingCons['activeSession'];
                        _showAdminClockOutDialog(techForDialog);
                      },
                    ),
                  IconButton(
                    icon: const Icon(Icons.picture_as_pdf_outlined, color: Colors.indigo, size: 20),
                    tooltip: 'Technician Dossier & Report',
                    onPressed: () => _showTechnicianReportModal(tech),
                  ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, color: AppTheme.primaryBlue, size: 20),
                    tooltip: 'Edit Details',
                    onPressed: () => _showEditTechnicianDialog(tech),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, color: AppTheme.accentRose, size: 20),
                    tooltip: 'Deactivate',
                    onPressed: () => _showDeleteTechnicianDialog(tech),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildLiveRadarList() {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (_liveLocations.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.radar_rounded, size: 64, color: isDark ? AppTheme.spotifyGreen : AppTheme.primaryBlue),
              const SizedBox(height: 12),
              const Text('No Technicians Currently Online', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              const SizedBox(height: 6),
              Text(
                'When field technicians toggle "Online" in their app, their live GPS coordinates and active service dispatch appear here in realtime.',
                textAlign: TextAlign.center,
                style: TextStyle(color: isDark ? AppTheme.textMediumEmphasis : const Color(0xFF64748B), fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Live GPS Tactical Map Card with OpenStreetMap
        Card(
          elevation: 2,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: SizedBox(
            height: 280,
            child: Stack(
              children: [
                Builder(
                  builder: (ctx) {
                    ll.LatLng centerPoint = const ll.LatLng(11.9416, 79.8083); // Puducherry default
                    if (_liveLocations.isNotEmpty) {
                      final first = _liveLocations.first;
                      final rawLat = first['currentLatitude'];
                      final rawLng = first['currentLongitude'];
                      final double lat = (rawLat is num) ? rawLat.toDouble() : 11.9416;
                      final double lng = (rawLng is num) ? rawLng.toDouble() : 79.8083;
                      centerPoint = ll.LatLng(lat, lng);
                    }

                    return FlutterMap(
                      options: MapOptions(
                        initialCenter: centerPoint,
                        initialZoom: 12.0,
                      ),
                      children: [
                        TileLayer(
                          urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                          userAgentPackageName: 'com.acservice.caringcooltech',
                        ),
                        MarkerLayer(
                          markers: _liveLocations.map((tech) {
                            final user = tech['user'] ?? {};
                            final name = user['name'] ?? 'Tech';
                            final rawLat = tech['currentLatitude'];
                            final rawLng = tech['currentLongitude'];
                            final double lat = (rawLat is num) ? rawLat.toDouble() : 11.9416;
                            final double lng = (rawLng is num) ? rawLng.toDouble() : 79.8083;

                            return Marker(
                              point: ll.LatLng(lat, lng),
                              width: 84,
                              height: 64,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF0F172A),
                                      borderRadius: BorderRadius.circular(6),
                                      boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
                                    ),
                                    child: Text(
                                      name,
                                      style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Container(
                                    padding: const EdgeInsets.all(5),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF16A34A),
                                      shape: BoxShape.circle,
                                      border: Border.all(color: Colors.white, width: 2),
                                      boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 4)],
                                    ),
                                    child: const Icon(Icons.two_wheeler, color: Colors.white, size: 16),
                                  ),
                                ],
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                    );
                  },
                ),
                Positioned(
                  top: 12,
                  left: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.92),
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 4)],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(color: Color(0xFF16A34A), shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${_liveLocations.length} Online Field Techs',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF166534)),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  top: 12,
                  right: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0284C7).withOpacity(0.9),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text(
                      'OPENSTREETMAP LIVE GPS',
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        ..._liveLocations.map((item) {
          final user = item['user'] ?? {};
          final lat = item['currentLatitude'];
          final lng = item['currentLongitude'];
          final jobs = (item['serviceJobs'] as List?) ?? [];
          final hasActiveJob = jobs.isNotEmpty;
          final areas = (item['serviceAreas'] as List?)?.join(', ') ?? '';

          return Card(
            margin: const EdgeInsets.only(bottom: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: isDark ? AppTheme.spotifySurface : const Color(0xFFDCFCE7),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.gps_fixed_rounded,
                          color: isDark ? AppTheme.spotifyGreen : const Color(0xFF16A34A),
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              user['name'] ?? 'Technician',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              '${user['phone'] ?? ''} • $areas',
                              style: TextStyle(
                                fontSize: 12,
                                color: isDark ? AppTheme.textMediumEmphasis : const Color(0xFF64748B),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: (isDark ? AppTheme.spotifyGreen : const Color(0xFF16A34A)).withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: isDark ? AppTheme.spotifyGreen : const Color(0xFF16A34A),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              'ONLINE',
                              style: TextStyle(
                                color: isDark ? AppTheme.spotifyGreen : const Color(0xFF15803D),
                                fontWeight: FontWeight.bold,
                                fontSize: 10,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isDark ? AppTheme.spotifyBlack : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: isDark ? AppTheme.spotifyBorder : const Color(0xFFE2E8F0)),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.my_location_rounded,
                          size: 16,
                          color: isDark ? AppTheme.spotifyGreen : AppTheme.primaryBlue,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'GPS Coords: ${lat ?? '13.0827'}, ${lng ?? '80.2707'} (Chennai Hub)',
                            style: TextStyle(
                              fontSize: 12,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              color: isDark ? AppTheme.textHighEmphasis : const Color(0xFF1E293B),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (hasActiveJob) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: (isDark ? AppTheme.spotifyGreen : AppTheme.accentTeal).withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'Active Dispatch: ${jobs[0]['booking']?['serviceType']?['name'] ?? 'HVAC Service'} (${jobs[0]['booking']?['customer']?['name'] ?? ''})',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: isDark ? AppTheme.spotifyGreen : AppTheme.accentTeal,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0F172A),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                          icon: const Icon(Icons.location_searching_rounded, color: Color(0xFF38BDF8), size: 16),
                          label: const Text('📍 Open Live Map Tracking', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                          onPressed: () {
                            final activeJobId = hasActiveJob ? (jobs[0]['id'] ?? 'demo-job-id') : 'demo-job-id';
                            final jobNumber = hasActiveJob ? (jobs[0]['jobNumber'] ?? 'JOB-ACTIVE') : 'JOB-CHENNAI';
                            final custName = hasActiveJob ? (jobs[0]['booking']?['customer']?['name'] ?? 'Customer') : 'Customer Location';
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => TechnicianLiveTrackingScreen(
                                  jobId: activeJobId,
                                  initialJobNumber: jobNumber,
                                  initialCustomerName: custName,
                                  initialTechName: user['name'] ?? 'Technician',
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Colors.redAccent),
                          foregroundColor: Colors.redAccent,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.logout_rounded, color: Colors.redAccent, size: 16),
                        label: const Text('Clock Out', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        onPressed: () {
                          final itemForDialog = Map<String, dynamic>.from(item);
                          final matchingCons = _consolidatedAttendance.firstWhere(
                            (c) => c['technicianId']?.toString() == item['id']?.toString(),
                            orElse: () => {},
                          );
                          itemForDialog['activeSession'] = matchingCons['activeSession'];
                          _showAdminClockOutDialog(itemForDialog);
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        }),
      ],
    );
  }

  Widget _buildShiftIntervalTile(Map<String, dynamic> s, {required bool isPendingClockOut, bool showDate = false}) {
    final inTime = _formatIsoTime(s['clockInAt']);
    final bool isItemPending = s['clockOutAt'] == null && (s['isPendingClockOut'] == true || isPendingClockOut);
    final outTime = isItemPending ? 'Pending Clock-Out' : _formatIsoTime(s['clockOutAt']);
    final mins = (s['totalMinutes'] ?? s['durationMinutes']) as num? ?? 0;
    final shiftDur = s['clockOutAt'] == null
        ? (isItemPending ? 'Pending Clock-Out' : 'In Progress')
        : '${(mins / 60).floor()}h ${mins.toInt() % 60}m';
    final lat = s['clockInLatitude'] as num?;
    final lng = s['clockInLongitude'] as num?;
    final bool isAuto8Pm = (s['notes'] ?? '').toString().contains('Auto clocked out at 8:00 PM');
    final dateTag = showDate ? _formatIsoDate(s['date'] ?? s['clockInAt']) : '';

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showDate && dateTag.isNotEmpty) ...[
            Text(dateTag, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF475569))),
            const SizedBox(height: 3),
          ],
          Row(
            children: [
              const Icon(Icons.login, size: 14, color: Color(0xFF16A34A)),
              const SizedBox(width: 4),
              Text('In: $inTime', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500)),
              const SizedBox(width: 10),
              const Icon(Icons.logout, size: 14, color: Color(0xFFDC2626)),
              const SizedBox(width: 4),
              Text('Out: $outTime', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500)),
              if (isAuto8Pm) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: AppTheme.primaryBlue.withValues(alpha: 0.3)),
                  ),
                  child: const Text('Auto 8 PM', style: TextStyle(fontSize: 9, fontWeight: FontWeight.bold, color: AppTheme.primaryBlue)),
                ),
              ],
              const Spacer(),
              Text(shiftDur, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF0F172A))),
              if (lat != null && lng != null) ...[
                const SizedBox(width: 4),
                const Icon(Icons.location_on, size: 12, color: AppTheme.primaryBlue),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAttendanceList() {
    final now = DateTime.now();
    final isToday = _selectedPeriod == AttendanceFilterPeriod.day &&
        _selectedTimesheetDate.year == now.year &&
        _selectedTimesheetDate.month == now.month &&
        _selectedTimesheetDate.day == now.day;

    final bounds = _computePeriodBounds();
    final startStr = DateFormat('yyyy-MM-dd').format(bounds.start);
    final endStr = DateFormat('yyyy-MM-dd').format(bounds.end);

    final summary = _attendanceSummary ?? {};
    final totalMins = summary['totalLoggedMinutes'] as int? ?? 0;
    final totalHoursStr = '${(totalMins / 60).floor()}h ${totalMins % 60}m';
    final activeTechsCount = summary['totalTechniciansActive'] ?? _consolidatedAttendance.where((t) => t['activeSession'] != null).length;
    final completedSessionsCount = summary['totalCompletedSessions'] ?? _attendanceLogs.where((l) => l['clockOutAt'] != null).length;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Period Filter Chips (Day / 1 Month / Quarter / 6 Months / 1 Year)
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final opt in [
                (AttendanceFilterPeriod.day, 'Day'),
                (AttendanceFilterPeriod.month, '1 Month'),
                (AttendanceFilterPeriod.quarter, 'Quarter'),
                (AttendanceFilterPeriod.halfYear, '6 Months'),
                (AttendanceFilterPeriod.year, '1 Year'),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 8, bottom: 10),
                  child: ChoiceChip(
                    label: Text(
                      opt.$2,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: _selectedPeriod == opt.$1 ? AppTheme.primaryBlue : const Color(0xFF475569),
                      ),
                    ),
                    selected: _selectedPeriod == opt.$1,
                    selectedColor: AppTheme.primaryBlue.withValues(alpha: 0.14),
                    side: BorderSide(
                      color: _selectedPeriod == opt.$1 ? AppTheme.primaryBlue : const Color(0xFFE2E8F0),
                    ),
                    onSelected: (selected) {
                      if (selected && _selectedPeriod != opt.$1) {
                        setState(() {
                          _selectedPeriod = opt.$1;
                        });
                        _loadAttendanceForCurrentFilter();
                      }
                    },
                  ),
                ),
            ],
          ),
        ),

        // Period Navigation Bar + Technician Filter + Download Actions
        Card(
          margin: const EdgeInsets.only(bottom: 14),
          elevation: 1,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.chevron_left),
                      tooltip: 'Previous Period',
                      onPressed: () => _stepPeriod(-1),
                    ),
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: _selectedPeriod == AttendanceFilterPeriod.day
                            ? () async {
                                final picked = await showDatePicker(
                                  context: context,
                                  initialDate: _selectedTimesheetDate,
                                  firstDate: DateTime(2025),
                                  lastDate: DateTime.now().add(const Duration(days: 30)),
                                );
                                if (picked != null) {
                                  setState(() => _selectedTimesheetDate = picked);
                                  _loadAttendanceForCurrentFilter();
                                }
                              }
                            : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                          child: Column(
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.calendar_month, color: AppTheme.primaryBlue, size: 17),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      bounds.shortTitle,
                                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (isToday) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(color: const Color(0xFFDCFCE7), borderRadius: BorderRadius.circular(4)),
                                      child: const Text('Today', style: TextStyle(color: Color(0xFF166534), fontSize: 10, fontWeight: FontWeight.bold)),
                                    ),
                                  ],
                                ],
                              ),
                              if (_selectedPeriod != AttendanceFilterPeriod.day)
                                Text(
                                  '$startStr  →  $endStr',
                                  style: const TextStyle(fontSize: 10, color: Color(0xFF64748B)),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.chevron_right),
                      tooltip: 'Next Period',
                      onPressed: () => _stepPeriod(1),
                    ),
                  ],
                ),
                const Divider(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String?>(
                        initialValue: _selectedFilterTechId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          prefixIcon: const Icon(Icons.person_search_outlined, size: 18),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        items: [
                          const DropdownMenuItem<String?>(
                            value: null,
                            child: Text('All Technicians', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          ),
                          ..._technicians.map((t) {
                            final id = t['id']?.toString();
                            final name = t['user']?['name'] ?? 'Technician';
                            return DropdownMenuItem<String?>(
                              value: id,
                              child: Text(name, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
                            );
                          }),
                        ],
                        onChanged: (val) {
                          setState(() => _selectedFilterTechId = val);
                          _loadAttendanceForCurrentFilter();
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF0F172A),
                          foregroundColor: Colors.white,
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.picture_as_pdf_outlined, color: Colors.redAccent, size: 17),
                        label: const Text('Download PDF', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        onPressed: () => _exportFilteredAttendance('pdf'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: AppTheme.primaryBlue),
                          foregroundColor: AppTheme.primaryBlue,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.table_view_outlined, size: 17),
                        label: const Text('Download CSV', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        onPressed: () => _exportFilteredAttendance('csv'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),

        if (_consolidatedAttendance.isEmpty && _attendanceLogs.isEmpty)
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.access_time_rounded, size: 56, color: Colors.grey.shade400),
                  const SizedBox(height: 12),
                  Text('No Timesheets in ${bounds.shortTitle}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16), textAlign: TextAlign.center),
                  const SizedBox(height: 6),
                  const Text(
                    'No clock-in shift intervals were recorded for the selected period/technician. Change the filter above to check another period.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF64748B), fontSize: 13),
                  ),
                ],
              ),
            ),
          )
        else ...[
          // Consolidated Timesheet Operations Header Card
          Card(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                gradient: const LinearGradient(
                  colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _selectedPeriod == AttendanceFilterPeriod.day
                            ? 'Field Shift Consolidation'
                            : '${bounds.label} Summary',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(color: const Color(0xFF16A34A).withOpacity(0.2), borderRadius: BorderRadius.circular(6)),
                        child: const Text('REALTIME GPS', style: TextStyle(color: Color(0xFF4ADE80), fontSize: 10, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _selectedPeriod == AttendanceFilterPeriod.day ? 'Active on Field' : 'Technicians',
                              style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 11),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _selectedPeriod == AttendanceFilterPeriod.day
                                  ? '$activeTechsCount Techs'
                                  : '${_technicianTotals.length} Techs',
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Completed Shifts', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11)),
                            const SizedBox(height: 2),
                            Text('$completedSessionsCount Shifts', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18)),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Total Logged Time', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11)),
                            const SizedBox(height: 2),
                            Text(totalHoursStr, style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.bold, fontSize: 18)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Multi-Day Consolidated Period View (1 Month / Quarter / 6 Months / 1 Year)
          if (_selectedPeriod != AttendanceFilterPeriod.day && _technicianTotals.isNotEmpty)
            ..._technicianTotals.map((tRec) {
              final user = tRec['user'] ?? {};
              final techName = user['name'] ?? tRec['technicianName'] ?? 'Technician';
              final techPhone = user['phone'] ?? tRec['phone'] ?? '';
              final techId = (tRec['technicianId'] ?? '').toString();
              final daysPresent = tRec['daysPresentCount'] ?? 0;
              final shiftsCount = tRec['totalSessionsCount'] ?? 0;
              final totalFmt = tRec['totalFormatted'] ?? '0h 0m';
              final avgFmt = tRec['avgFormatted'] ?? '0h 0m';
              final activeSession = tRec['activeSession'];
              final bool isWorkingNow = activeSession != null;
              final bool isPendingClockOut = isWorkingNow && (tRec['isPendingClockOut'] == true || activeSession['isPendingClockOut'] == true);
              final List sessions = (tRec['sessions'] as List?) ?? [];

              final techObj = _technicians.firstWhere(
                (t) => t['id'] == techId,
                orElse: () => {'id': techId, 'user': {'name': techName, 'phone': techPhone}},
              );
              final techForDialog = Map<String, dynamic>.from(techObj);
              techForDialog['activeSession'] = activeSession;

              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          CircleAvatar(
                            radius: 20,
                            backgroundColor: isWorkingNow ? const Color(0xFFDCFCE7) : const Color(0xFFEFF6FF),
                            child: Icon(
                              isWorkingNow ? Icons.engineering : Icons.person_outline,
                              color: isWorkingNow ? const Color(0xFF16A34A) : AppTheme.primaryBlue,
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(techName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                                Text(techPhone, style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                              ],
                            ),
                          ),
                          if (isWorkingNow)
                            InkWell(
                              onTap: () => _showAdminClockOutDialog(techForDialog),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEF2F2),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.redAccent.withValues(alpha: 0.4)),
                                ),
                                child: Text(
                                  isPendingClockOut ? 'CLOSE SHIFT' : 'CLOCK OUT',
                                  style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.redAccent),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Days Worked', style: TextStyle(fontSize: 10, color: Color(0xFF64748B))),
                                Text('$daysPresent days ($shiftsCount shifts)', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A))),
                              ],
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                const Text('Avg / Day', style: TextStyle(fontSize: 10, color: Color(0xFF64748B))),
                                Text(avgFmt, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A))),
                              ],
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                const Text('Total Hours', style: TextStyle(fontSize: 10, color: Color(0xFF64748B))),
                                Text(totalFmt, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppTheme.primaryBlue)),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Theme(
                        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          childrenPadding: const EdgeInsets.only(top: 6),
                          title: Text(
                            'Shift History (${sessions.length} entries)',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppTheme.primaryBlue),
                          ),
                          children: sessions.map((s) {
                            return _buildShiftIntervalTile(
                              Map<String, dynamic>.from(s as Map),
                              isPendingClockOut: isPendingClockOut,
                              showDate: true,
                            );
                          }).toList(),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.primaryBlue,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                padding: const EdgeInsets.symmetric(vertical: 10),
                              ),
                              icon: const Icon(Icons.assessment_outlined, size: 16),
                              label: const Text('View Overview', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                              onPressed: () => _showTechnicianReportModal(
                                techObj,
                                initialStartDate: startStr,
                                initialEndDate: endStr,
                                initialPeriodLabel: bounds.label,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(color: Color(0xFFCBD5E1)),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                padding: const EdgeInsets.symmetric(vertical: 10),
                              ),
                              icon: const Icon(Icons.picture_as_pdf_outlined, color: Colors.redAccent, size: 16),
                              label: const Text('Download PDF', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0F172A))),
                              onPressed: () async {
                                try {
                                  final pdfUrl = await ref.read(apiRepositoryProvider).getTechnicianReportPdfUrl(
                                        techId,
                                        startDate: startStr,
                                        endDate: endStr,
                                        periodLabel: bounds.label,
                                      );
                                  final uri = Uri.parse(pdfUrl);
                                  final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
                                  if (!launched) {
                                    await Clipboard.setData(ClipboardData(text: pdfUrl));
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('PDF download failed: $e'), backgroundColor: Colors.red),
                                    );
                                  }
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            })

          // Daily View: Consolidated Technician Cards
          else if (_consolidatedAttendance.isNotEmpty)
            ..._consolidatedAttendance.map((techRecord) {
              final user = techRecord['user'] ?? {};
              final techName = user['name'] ?? techRecord['technicianName'] ?? 'Technician';
              final techPhone = user['phone'] ?? techRecord['phone'] ?? '';
              final techId = techRecord['technicianId'] as String? ?? '';
              final totalMinutes = techRecord['totalMinutes'] as int? ?? 0;
              final consStr = techRecord['consolidatedFormatted'] ?? '${(totalMinutes / 60).floor()}h ${totalMinutes % 60}m';
              final activeSession = techRecord['activeSession'];
              final sessions = (techRecord['sessions'] as List?) ?? [];
              final bool isWorkingNow = activeSession != null;

              final techObj = _technicians.firstWhere(
                (t) => t['id'] == techId,
                orElse: () => {
                  'id': techId,
                  'user': {'name': techName, 'phone': techPhone}
                },
              );

              final techForDialog = Map<String, dynamic>.from(techObj);
              techForDialog['activeSession'] = activeSession;
              techForDialog['date'] = techRecord['date'];

              final bool isPendingClockOut = activeSession != null &&
                  (techRecord['isPendingClockOut'] == true || activeSession['isPendingClockOut'] == true);

              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Technician Header Row
                      Row(
                        children: [
                          CircleAvatar(
                            radius: 20,
                            backgroundColor: isWorkingNow ? const Color(0xFFDCFCE7) : const Color(0xFFF1F5F9),
                            child: Icon(
                              isWorkingNow ? Icons.engineering : Icons.person_outline,
                              color: isWorkingNow ? const Color(0xFF16A34A) : const Color(0xFF64748B),
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(techName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                                Text(techPhone, style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                              ],
                            ),
                          ),
                          if (isWorkingNow) ...[
                            InkWell(
                              onTap: () => _showAdminClockOutDialog(techForDialog),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEF2F2),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.redAccent.withOpacity(0.4)),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.logout_rounded, size: 12, color: Colors.redAccent),
                                    SizedBox(width: 4),
                                    Text('CLOCK OUT', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.redAccent)),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: isWorkingNow
                                  ? (isPendingClockOut ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7))
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isWorkingNow
                                    ? (isPendingClockOut ? Colors.amber.shade400 : const Color(0xFFBBF7D0))
                                    : const Color(0xFFE2E8F0),
                              ),
                            ),
                            child: Text(
                              isWorkingNow
                                  ? (isPendingClockOut ? '⚠️ CLOCK-OUT PENDING' : '🟢 ACTIVE (GPS ON)')
                                  : 'COMPLETED',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: isWorkingNow
                                    ? (isPendingClockOut ? Colors.amber.shade900 : const Color(0xFF15803D))
                                    : const Color(0xFF64748B),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),

                      // Consolidated Duration Badge
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.timer_outlined, size: 16, color: AppTheme.primaryBlue),
                                const SizedBox(width: 6),
                                Text('Consolidated Time: $consStr', style: const TextStyle(fontWeight: FontWeight.bold, color: AppTheme.primaryBlue, fontSize: 12)),
                              ],
                            ),
                            Text('${sessions.length} Shift Session${sessions.length > 1 ? "s" : ""}', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (isWorkingNow) ...[
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: isPendingClockOut ? Colors.orange.shade800 : Colors.redAccent,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              padding: const EdgeInsets.symmetric(vertical: 9),
                            ),
                            icon: const Icon(Icons.logout_rounded, color: Colors.white, size: 16),
                            label: Text(
                              isPendingClockOut
                                  ? 'Admin Clock Out (Select Working Hours)'
                                  : 'Admin Clock Out (End Active Shift)',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                            ),
                            onPressed: () => _showAdminClockOutDialog(techForDialog),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Individual Shift Intervals breakdown
                      if (sessions.isNotEmpty) ...[
                        const Text('Shift Intervals & GPS Stamps (IST):', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                        const SizedBox(height: 6),
                        ...sessions.map((s) {
                          return _buildShiftIntervalTile(
                            Map<String, dynamic>.from(s as Map),
                            isPendingClockOut: isPendingClockOut,
                          );
                        }),
                      ],
                      const SizedBox(height: 10),

                      // Action buttons: Overview details + PDF Download
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.primaryBlue,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                padding: const EdgeInsets.symmetric(vertical: 10),
                              ),
                              icon: const Icon(Icons.assessment_outlined, size: 16),
                              label: const Text('View Overview', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                              onPressed: () => _showTechnicianReportModal(techObj),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(color: Color(0xFFCBD5E1)),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                padding: const EdgeInsets.symmetric(vertical: 10),
                              ),
                              icon: const Icon(Icons.picture_as_pdf_outlined, color: Colors.redAccent, size: 16),
                              label: const Text('Download PDF', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0F172A))),
                              onPressed: () => _showTechnicianReportModal(techObj),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            })
          else
            ..._attendanceLogs.map((log) {
              final tech = log['technician']?['user'] ?? {};
              final date = _formatIsoDate(log['date'] ?? log['clockInAt']);
              final clockIn = _formatIsoTime(log['clockInAt']);
              final clockOut = _formatIsoTime(log['clockOutAt']);
              final totalMins = log['totalMinutes'] ?? 0;
              final hoursStr = '${(totalMins / 60).floor()}h ${totalMins % 60}m';

              return Card(
                margin: const EdgeInsets.only(bottom: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(tech['name'] ?? 'Technician', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                            Text('$date • In: $clockIn  Out: $clockOut', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                          ],
                        ),
                      ),
                      Text(hoursStr, style: const TextStyle(fontWeight: FontWeight.bold, color: AppTheme.primaryBlue, fontSize: 12)),
                    ],
                  ),
                ),
              );
            }),
        ],
      ],
    );
  }
}

class _RadarGridPainter extends CustomPainter {
  final bool isDark;
  _RadarGridPainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxRadius = size.shortestSide * 0.48;

    final ringPaint = Paint()
      ..color = (isDark ? AppTheme.spotifyGreen : AppTheme.primaryBlue).withValues(alpha: isDark ? 0.12 : 0.08)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;

    final crossPaint = Paint()
      ..color = (isDark ? AppTheme.spotifyGreen : AppTheme.primaryBlue).withValues(alpha: isDark ? 0.08 : 0.05)
      ..strokeWidth = 1.0;

    // Draw concentric rings
    canvas.drawCircle(center, maxRadius * 0.33, ringPaint);
    canvas.drawCircle(center, maxRadius * 0.66, ringPaint);
    canvas.drawCircle(center, maxRadius, ringPaint);

    // Crosshairs
    canvas.drawLine(Offset(center.dx, center.dy - maxRadius), Offset(center.dx, center.dy + maxRadius), crossPaint);
    canvas.drawLine(Offset(center.dx - maxRadius, center.dy), Offset(center.dx + maxRadius, center.dy), crossPaint);

    // Central hub dot
    final centerDotPaint = Paint()
      ..color = (isDark ? AppTheme.spotifyGreen : AppTheme.primaryBlue).withValues(alpha: 0.6)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 4, centerDotPaint);
  }

  @override
  bool shouldRepaint(covariant _RadarGridPainter oldDelegate) => oldDelegate.isDark != isDark;
}
