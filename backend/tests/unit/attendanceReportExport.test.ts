import request from 'supertest';
import * as jwt from 'jsonwebtoken';
import { Role } from '@prisma/client';
import { prisma } from '../../src/prisma';
import { app } from '../../src/app';
import { config } from '../../src/config';
import {
  buildAttendanceCsv,
  buildTechnicianTotals
} from '../../src/services/attendanceReportExportService';

describe('Attendance Multi-Period Report & PDF/CSV Export', () => {
  const adminToken = jwt.sign(
    { userId: 'admin-1', email: 'admin@coolops.com', role: Role.ADMIN },
    config.jwt.accessSecret
  );

  afterEach(() => {
    jest.restoreAllMocks();
  });

  it('aggregates technicianTotals accurately across multiple days/months', () => {
    const totals = buildTechnicianTotals([
      {
        technicianId: 't-1',
        technicianName: 'VIJAY.A',
        user: { name: 'VIJAY.A', phone: '8248479169', email: 'v@c.com' },
        phone: '8248479169',
        date: '2026-10-01',
        totalMinutes: 600,
        sessionsCount: 1,
        activeSession: null,
        consolidatedFormatted: '10h 0m',
        sessions: [{ id: 's1', totalMinutes: 600 }]
      },
      {
        technicianId: 't-1',
        technicianName: 'VIJAY.A',
        user: { name: 'VIJAY.A', phone: '8248479169', email: 'v@c.com' },
        phone: '8248479169',
        date: '2026-11-15',
        totalMinutes: 480,
        sessionsCount: 2,
        activeSession: null,
        consolidatedFormatted: '8h 0m',
        sessions: [{ id: 's2', totalMinutes: 240 }, { id: 's3', totalMinutes: 240 }]
      }
    ]);

    expect(totals).toHaveLength(1);
    expect(totals[0].daysPresentCount).toBe(2);
    expect(totals[0].totalSessionsCount).toBe(3);
    expect(totals[0].totalMinutes).toBe(1080);
    expect(totals[0].totalFormatted).toBe('18h 0m');
    expect(totals[0].avgFormatted).toBe('9h 0m');
  });

  it('builds IST CSV with summary header and shift rows', () => {
    const sampleLogs = [
      {
        id: 'l-1',
        technicianId: 't-1',
        date: new Date('2026-12-08T00:00:00.000Z'),
        clockInAt: new Date('2026-12-08T04:00:00.000Z'),
        clockOutAt: new Date('2026-12-08T14:30:00.000Z'),
        totalMinutes: 630,
        notes: 'AC Service',
        technician: { user: { name: 'VIJAY.A', phone: '8248479169', email: 'v@c.com' } }
      }
    ];
    const totals = buildTechnicianTotals([
      {
        technicianId: 't-1',
        technicianName: 'VIJAY.A',
        user: { name: 'VIJAY.A', phone: '8248479169', email: 'v@c.com' },
        phone: '8248479169',
        date: '2026-12-08',
        totalMinutes: 630,
        sessionsCount: 1,
        activeSession: null,
        consolidatedFormatted: '10h 30m',
        sessions: [sampleLogs[0]]
      }
    ]);

    const csv = buildAttendanceCsv(sampleLogs, totals, {
      startDate: '2026-12-01',
      endDate: '2026-12-31',
      periodLabel: '1 Month (Dec 2026)'
    });

    expect(csv).toContain('1 Month (Dec 2026)');
    expect(csv).toContain('"VIJAY.A"');
    expect(csv).toContain('10h 30m');
    expect(csv).toContain('2026-12-08');
  });

  it('GET /api/v1/attendance/report?format=pdf generates a multi-page PDF binary response', async () => {
    // Mock 55 logs to verify multi-page PDF pagination works cleanly without error
    const manyLogs = Array.from({ length: 55 }, (_, i) => ({
      id: `log-${i}`,
      technicianId: 'tech-1',
      date: new Date('2026-10-01T00:00:00.000Z'),
      clockInAt: new Date('2026-10-01T04:00:00.000Z'),
      clockOutAt: new Date('2026-10-01T14:30:00.000Z'),
      totalMinutes: 630,
      notes: `Shift entry #${i + 1}`,
      technician: {
        user: { name: 'VIJAY.A', phone: '8248479169', email: 'vijay@coolops.com' }
      }
    }));

    // autoCloseExpiredShifts call
    jest.spyOn(prisma.technicianAttendance, 'findMany')
      .mockResolvedValueOnce([])
      .mockResolvedValueOnce(manyLogs as any);

    const res = await request(app)
      .get('/api/v1/attendance/report')
      .query({
        startDate: '2026-10-01',
        endDate: '2026-12-31',
        periodLabel: '1 Quarter (Q4 2026)',
        format: 'pdf'
      })
      .set('Authorization', `Bearer ${adminToken}`);

    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toContain('application/pdf');
    expect(res.body.toString('utf8', 0, 5)).toBe('%PDF-');
  });
});
