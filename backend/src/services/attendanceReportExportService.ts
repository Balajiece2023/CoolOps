import PDFDocument from 'pdfkit';
import { Response } from 'express';

export interface AttendanceReportMetadata {
  startDate?: string;
  endDate?: string;
  periodLabel?: string;
  technicianName?: string;
}

export interface ConsolidatedDailyRecord {
  technicianId: string;
  technicianName: string;
  user: {
    name: string;
    phone: string;
    email: string;
  };
  phone: string;
  date: string;
  totalMinutes: number;
  sessionsCount: number;
  activeSession: any;
  isPendingClockOut?: boolean;
  consolidatedFormatted: string;
  sessions: any[];
}

export interface TechnicianPeriodTotal {
  technicianId: string;
  technicianName: string;
  user: {
    name: string;
    phone: string;
    email: string;
  };
  phone: string;
  daysPresentCount: number;
  totalSessionsCount: number;
  totalMinutes: number;
  totalFormatted: string;
  avgMinutesPerDay: number;
  avgFormatted: string;
  activeSession: any;
  isPendingClockOut: boolean;
  sessions: any[];
}

export function formatMinutesAsHm(mins: number): string {
  const safe = Math.max(0, Math.round(mins));
  return `${Math.floor(safe / 60)}h ${safe % 60}m`;
}

export function formatIstTime(dateInput: Date | string | null | undefined): string {
  if (!dateInput) return 'Active';
  const d = new Date(dateInput);
  if (isNaN(d.getTime())) return String(dateInput);
  return d.toLocaleTimeString('en-IN', {
    timeZone: 'Asia/Kolkata',
    hour: '2-digit',
    minute: '2-digit',
    hour12: true
  });
}

export function formatIstDate(dateInput: Date | string | null | undefined): string {
  if (!dateInput) return '-';
  const d = new Date(dateInput);
  if (isNaN(d.getTime())) return String(dateInput);
  return d.toLocaleDateString('en-IN', {
    timeZone: 'Asia/Kolkata',
    day: '2-digit',
    month: 'short',
    year: 'numeric'
  });
}

function escapeCsvCell(value: string): string {
  const clean = value.replace(/"/g, '""');
  return `"${clean}"`;
}

/**
 * Aggregates daily consolidated attendance records into per-technician totals
 * across the entire filtered period (1 Month, 1 Quarter, 6 Months, 1 Year, etc.).
 */
export function buildTechnicianTotals(
  consolidatedList: ConsolidatedDailyRecord[]
): TechnicianPeriodTotal[] {
  const map = new Map<string, TechnicianPeriodTotal & { _dateSet: Set<string> }>();

  for (const dayRec of consolidatedList) {
    let entry = map.get(dayRec.technicianId);
    if (!entry) {
      entry = {
        technicianId: dayRec.technicianId,
        technicianName: dayRec.technicianName,
        user: dayRec.user,
        phone: dayRec.phone,
        daysPresentCount: 0,
        totalSessionsCount: 0,
        totalMinutes: 0,
        totalFormatted: '0h 0m',
        avgMinutesPerDay: 0,
        avgFormatted: '0h 0m',
        activeSession: null,
        isPendingClockOut: false,
        sessions: [],
        _dateSet: new Set<string>()
      };
      map.set(dayRec.technicianId, entry);
    }

    entry._dateSet.add(dayRec.date);
    entry.totalMinutes += dayRec.totalMinutes;
    entry.totalSessionsCount += dayRec.sessionsCount;

    if (dayRec.activeSession && !entry.activeSession) {
      entry.activeSession = dayRec.activeSession;
    }
    if (dayRec.isPendingClockOut) {
      entry.isPendingClockOut = true;
    }

    for (const s of dayRec.sessions) {
      entry.sessions.push({
        ...s,
        date: dayRec.date
      });
    }
  }

  return Array.from(map.values())
    .map(({ _dateSet, ...rest }) => {
      const daysPresentCount = _dateSet.size;
      const avgMinutesPerDay = daysPresentCount > 0 ? Math.round(rest.totalMinutes / daysPresentCount) : 0;
      return {
        ...rest,
        daysPresentCount,
        totalFormatted: formatMinutesAsHm(rest.totalMinutes),
        avgMinutesPerDay,
        avgFormatted: formatMinutesAsHm(avgMinutesPerDay)
      };
    })
    .sort((a, b) => {
      if (Boolean(a.activeSession) !== Boolean(b.activeSession)) {
        return a.activeSession ? -1 : 1;
      }
      return b.totalMinutes - a.totalMinutes;
    });
}

/**
 * Generates an Excel-friendly CSV string for filtered attendance logs in IST.
 */
export function buildAttendanceCsv(
  logs: any[],
  technicianTotals: TechnicianPeriodTotal[],
  metadata: AttendanceReportMetadata
): string {
  const lines: string[] = [];

  lines.push(`"Caring Cool Tech - Technician Attendance Report"`);
  lines.push(
    `"Period","${metadata.periodLabel || 'Custom Range'}","From","${metadata.startDate || 'All'}","To","${metadata.endDate || 'All'}"`
  );
  lines.push('');

  // Technician Consolidated Summary Block
  lines.push('Technician Name,Phone,Days Present,Total Shifts,Total Duration,Total Hours (Dec),Avg Hours/Day');
  for (const t of technicianTotals) {
    lines.push(
      [
        escapeCsvCell(t.technicianName),
        escapeCsvCell(t.phone),
        String(t.daysPresentCount),
        String(t.totalSessionsCount),
        escapeCsvCell(t.totalFormatted),
        (t.totalMinutes / 60).toFixed(2),
        escapeCsvCell(t.avgFormatted)
      ].join(',')
    );
  }

  lines.push('');
  lines.push('Date,Technician Name,Phone,Clock In (IST),Clock Out (IST),Duration,Duration (Hours),Notes');

  for (const l of logs) {
    const mins = l.totalMinutes
      ? l.totalMinutes
      : l.clockOutAt
        ? Math.max(1, Math.round((new Date(l.clockOutAt).getTime() - new Date(l.clockInAt).getTime()) / 60000))
        : 0;
    const dateStr = new Date(l.date).toISOString().slice(0, 10);
    const techName = l.technician?.user?.name || 'Technician';
    const techPhone = l.technician?.user?.phone || '';
    const inStr = formatIstTime(l.clockInAt);
    const outStr = l.clockOutAt ? formatIstTime(l.clockOutAt) : 'Active Session';

    lines.push(
      [
        dateStr,
        escapeCsvCell(techName),
        escapeCsvCell(techPhone),
        escapeCsvCell(inStr),
        escapeCsvCell(outStr),
        escapeCsvCell(l.clockOutAt ? formatMinutesAsHm(mins) : 'In Progress'),
        (mins / 60).toFixed(2),
        escapeCsvCell(l.notes || '')
      ].join(',')
    );
  }

  return lines.join('\n');
}

/**
 * Generates a clean, multi-page A4 PDF attendance report for any range
 * (Daily, 1 Month, 1 Quarter, 6 Months, 1 Year).
 */
export function generateAttendancePdfReport({
  res,
  logs,
  technicianTotals,
  summary,
  metadata,
  filename
}: {
  res: Response;
  logs: any[];
  technicianTotals: TechnicianPeriodTotal[];
  summary: {
    totalLoggedMinutes: number;
    totalTechniciansActive: number;
    totalCompletedSessions: number;
  };
  metadata: AttendanceReportMetadata;
  filename: string;
}) {
  const doc = new PDFDocument({ margin: 40, size: 'A4', bufferPages: true });

  res.setHeader('Content-Type', 'application/pdf');
  res.setHeader('Content-Disposition', `attachment; filename="${filename}"`);
  doc.pipe(res);

  const pageBottomY = 760;

  const drawSummaryTableHeader = (y: number): number => {
    doc.rect(40, y, 515, 20).fill('#0F172A');
    doc.fontSize(8).fillColor('#FFFFFF');
    doc.text('Technician', 46, y + 6, { width: 145 });
    doc.text('Phone', 195, y + 6, { width: 85 });
    doc.text('Days', 285, y + 6, { width: 45 });
    doc.text('Shifts', 335, y + 6, { width: 45 });
    doc.text('Total Hours', 385, y + 6, { width: 85 });
    doc.text('Avg / Day', 475, y + 6, { width: 75 });
    return y + 20;
  };

  const drawLogsTableHeader = (y: number): number => {
    doc.rect(40, y, 515, 20).fill('#0F172A');
    doc.fontSize(8).fillColor('#FFFFFF');
    doc.text('Date', 46, y + 6, { width: 65 });
    doc.text('Technician', 115, y + 6, { width: 105 });
    doc.text('Clock In', 225, y + 6, { width: 65 });
    doc.text('Clock Out', 295, y + 6, { width: 65 });
    doc.text('Duration', 365, y + 6, { width: 60 });
    doc.text('Notes', 430, y + 6, { width: 120 });
    return y + 20;
  };

  // Header
  doc.fontSize(18).fillColor('#1E75BB').text('CARING COOL TECH', 40, 36);
  doc.fontSize(9).fillColor('#64748B').text('GR FL NO.1 NETHAGI NAGAR VALARAMPET PUDUCHERRY - 605 004', 40, 58);
  doc.text(`Generated (IST): ${new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' })}`, 40, 70);

  doc.strokeColor('#CBD5E1').lineWidth(1).moveTo(40, 86).lineTo(555, 86).stroke();

  // Title & Filter Box
  doc.fontSize(13).fillColor('#0F172A').text('TECHNICIAN ATTENDANCE & TIMESHEET REPORT', 40, 96);
  doc.rect(40, 116, 515, 42).fillAndStroke('#F8FAFC', '#E2E8F0');
  doc.fontSize(9).fillColor('#0F172A');
  const rangeText = metadata.startDate && metadata.endDate
    ? `${metadata.startDate} to ${metadata.endDate}`
    : 'All Recorded Dates';
  doc.text(`Period: ${metadata.periodLabel || 'Custom'} (${rangeText})`, 50, 125);
  doc.text(`Technician Filter: ${metadata.technicianName || 'All Technicians'}`, 50, 141);

  // KPI Boxes
  const kpiY = 168;
  const colW = 128;
  const kpis = [
    { label: 'Technicians', val: `${technicianTotals.length}` },
    { label: 'Total Shifts', val: `${logs.length}` },
    { label: 'Completed Shifts', val: `${summary.totalCompletedSessions}` },
    { label: 'Total Logged Time', val: formatMinutesAsHm(summary.totalLoggedMinutes) }
  ];

  kpis.forEach((k, idx) => {
    const x = 40 + idx * colW;
    doc.rect(x, kpiY, colW - 6, 40).fillAndStroke('#EFF6FF', '#BFDBFE');
    doc.fontSize(8).fillColor('#475569').text(k.label, x + 8, kpiY + 7);
    doc.fontSize(12).fillColor('#0F172A').text(k.val, x + 8, kpiY + 20);
  });

  // Section 1: Technician Consolidated Summary Table
  let currentY = 222;
  doc.fontSize(11).fillColor('#0284C7').text('1. Technician Consolidated Summary', 40, currentY);
  currentY += 16;
  currentY = drawSummaryTableHeader(currentY);

  if (technicianTotals.length === 0) {
    doc.fontSize(9).fillColor('#64748B').text('No attendance records found for the selected filter period.', 46, currentY + 8);
    currentY += 26;
  } else {
    technicianTotals.forEach((t, idx) => {
      if (currentY > pageBottomY - 22) {
        doc.addPage();
        currentY = 40;
        currentY = drawSummaryTableHeader(currentY);
      }
      const bg = idx % 2 === 0 ? '#FFFFFF' : '#F8FAFC';
      doc.rect(40, currentY, 515, 18).fillAndStroke(bg, '#E2E8F0');
      doc.fontSize(8).fillColor('#1E293B');
      doc.text(t.technicianName.slice(0, 26), 46, currentY + 5, { width: 145 });
      doc.text((t.phone || '-').slice(0, 16), 195, currentY + 5, { width: 85 });
      doc.text(`${t.daysPresentCount}d`, 285, currentY + 5, { width: 45 });
      doc.text(`${t.totalSessionsCount}`, 335, currentY + 5, { width: 45 });
      doc.text(t.totalFormatted, 385, currentY + 5, { width: 85 });
      doc.text(t.avgFormatted, 475, currentY + 5, { width: 75 });
      currentY += 18;
    });
  }

  // Section 2: Detailed Shift Intervals Table
  currentY += 18;
  if (currentY > pageBottomY - 60) {
    doc.addPage();
    currentY = 40;
  }
  doc.fontSize(11).fillColor('#0284C7').text(`2. Detailed Shift Intervals (${logs.length} Records)`, 40, currentY);
  currentY += 16;
  currentY = drawLogsTableHeader(currentY);

  if (logs.length === 0) {
    doc.fontSize(9).fillColor('#64748B').text('No clock-in / clock-out shift entries in this period.', 46, currentY + 8);
  } else {
    logs.forEach((l, idx) => {
      if (currentY > pageBottomY - 22) {
        doc.addPage();
        currentY = 40;
        currentY = drawLogsTableHeader(currentY);
      }

      const mins = l.totalMinutes
        ? l.totalMinutes
        : l.clockOutAt
          ? Math.max(1, Math.round((new Date(l.clockOutAt).getTime() - new Date(l.clockInAt).getTime()) / 60000))
          : 0;

      const bg = idx % 2 === 0 ? '#FFFFFF' : '#F8FAFC';
      doc.rect(40, currentY, 515, 18).fillAndStroke(bg, '#E2E8F0');
      doc.fontSize(7.5).fillColor('#334155');
      doc.text(new Date(l.date).toISOString().slice(0, 10), 46, currentY + 5, { width: 65 });
      doc.text((l.technician?.user?.name || 'Tech').slice(0, 20), 115, currentY + 5, { width: 105 });
      doc.text(formatIstTime(l.clockInAt), 225, currentY + 5, { width: 65 });
      doc.text(l.clockOutAt ? formatIstTime(l.clockOutAt) : 'Active', 295, currentY + 5, { width: 65 });
      doc.text(l.clockOutAt ? formatMinutesAsHm(mins) : 'In Prog', 365, currentY + 5, { width: 60 });
      doc.text((l.notes || '-').slice(0, 25), 430, currentY + 5, { width: 120 });
      currentY += 18;
    });
  }

  // Page numbers footer across all pages
  const range = doc.bufferedPageRange();
  for (let i = 0; i < range.count; i++) {
    doc.switchToPage(i);
    doc.strokeColor('#E2E8F0').lineWidth(0.5).moveTo(40, 780).lineTo(555, 780).stroke();
    doc.fontSize(7.5).fillColor('#94A3B8').text(
      `CARING COOL TECH • Attendance Report • Page ${i + 1} of ${range.count}`,
      40,
      788,
      { align: 'center', width: 515 }
    );
  }

  doc.end();
}
