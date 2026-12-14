import request from 'supertest';
import * as jwt from 'jsonwebtoken';
import { Role } from '@prisma/client';
import { prisma } from '../../src/prisma';
import { app } from '../../src/app';
import { config } from '../../src/config';
import {
  AUTO_CLOCK_OUT_NOTE,
  autoCloseExpiredShifts,
  getAutoClockOutCutoff,
  getIstDateBucket
} from '../../src/services/attendanceAutoCloseService';

describe('Attendance 8:00 PM IST Auto Clock-Out Service', () => {
  afterEach(() => {
    jest.restoreAllMocks();
  });

  it('maps IST midnight-to-05:29 AM timestamps to the proper IST date bucket', () => {
    // 2026-12-08 00:15:00 IST === 2026-12-07 18:45:00 UTC
    const earlyMorningIst = new Date('2026-12-07T18:45:00.000Z');
    expect(getIstDateBucket(earlyMorningIst).toISOString()).toBe('2026-12-08T00:00:00.000Z');
  });

  it('sets cutoff to same-day 8:00 PM IST (14:30 UTC) when clocked in before 8:00 PM IST', () => {
    // 09:30 AM IST on 2026-12-08 === 04:00:00 UTC
    const clockInMorning = new Date('2026-12-08T04:00:00.000Z');
    const cutoff = getAutoClockOutCutoff(clockInMorning);
    // 8:00 PM IST on 2026-12-08 === 14:30:00 UTC
    expect(cutoff.toISOString()).toBe('2026-12-08T14:30:00.000Z');
  });

  it('sets cutoff to next-day 8:00 PM IST when clocked in at or after 8:00 PM IST (extension shift)', () => {
    // 08:15 PM IST on 2026-12-08 === 14:45:00 UTC
    const clockInExtension = new Date('2026-12-08T14:45:00.000Z');
    const cutoff = getAutoClockOutCutoff(clockInExtension);
    expect(cutoff.toISOString()).toBe('2026-12-09T14:30:00.000Z');
  });

  it('closes pre-8PM open shift with exact 8:00 PM IST timestamp (no 8h cap) and marks technician offline', async () => {
    const clockInAt = new Date('2026-12-08T04:00:00.000Z'); // 9:30 AM IST
    const nowAfter8Pm = new Date('2026-12-08T14:35:00.000Z'); // 8:05 PM IST

    const findManySpy = jest.spyOn(prisma.technicianAttendance, 'findMany').mockResolvedValue([
      {
        id: 'att-1',
        technicianId: 'tech-1',
        date: new Date('2026-12-08T00:00:00.000Z'),
        clockInAt,
        clockOutAt: null,
        notes: 'Morning field shift'
      } as any
    ]);

    const updateManySpy = jest.spyOn(prisma.technicianAttendance, 'updateMany').mockResolvedValue({ count: 1 });
    const countSpy = jest.spyOn(prisma.technicianAttendance, 'count').mockResolvedValue(0);
    const techUpdateSpy = jest.spyOn(prisma.technician, 'update').mockResolvedValue({ id: 'tech-1', isOnline: false } as any);

    const result = await autoCloseExpiredShifts({ now: nowAfter8Pm });

    expect(findManySpy).toHaveBeenCalledTimes(1);
    expect(result.closedSessionIds).toEqual(['att-1']);
    expect(result.affectedTechnicianIds).toEqual(['tech-1']);

    // 9:30 AM IST -> 8:00 PM IST = 10h 30m = 630 mins (not capped to 480)
    expect(updateManySpy).toHaveBeenCalledWith({
      where: { id: 'att-1', clockOutAt: null },
      data: {
        clockOutAt: new Date('2026-12-08T14:30:00.000Z'),
        totalMinutes: 630,
        notes: `Morning field shift; ${AUTO_CLOCK_OUT_NOTE}`
      }
    });
    expect(countSpy).toHaveBeenCalledTimes(1);
    expect(techUpdateSpy).toHaveBeenCalledWith({
      where: { id: 'tech-1' },
      data: { isOnline: false, isAvailable: false }
    });
  });

  it('keeps an extension shift (clocked in after 8:00 PM IST) active during evening hours', async () => {
    const extensionClockInAt = new Date('2026-12-08T14:40:00.000Z'); // 8:10 PM IST
    const nowNight = new Date('2026-12-08T16:30:00.000Z'); // 10:00 PM IST

    jest.spyOn(prisma.technicianAttendance, 'findMany').mockResolvedValue([
      {
        id: 'att-ext',
        technicianId: 'tech-1',
        date: new Date('2026-12-08T00:00:00.000Z'),
        clockInAt: extensionClockInAt,
        clockOutAt: null,
        notes: 'Extended installation'
      } as any
    ]);

    const updateManySpy = jest.spyOn(prisma.technicianAttendance, 'updateMany').mockResolvedValue({ count: 1 });

    const result = await autoCloseExpiredShifts({ now: nowNight });

    expect(result.closedSessionIds).toEqual([]);
    expect(updateManySpy).not.toHaveBeenCalled();
  });

  it('POST /api/v1/technicians/location does not force technician online when no active session exists', async () => {
    const techToken = jwt.sign(
      { userId: 'u-tech-1', email: 'tech@coolops.com', role: Role.TECHNICIAN, technicianId: 'tech-1' },
      config.jwt.accessSecret
    );

    jest.spyOn(prisma.technicianAttendance, 'findMany').mockResolvedValue([]);
    jest.spyOn(prisma.technicianAttendance, 'findFirst').mockResolvedValue(null);
    const techUpdateSpy = jest.spyOn(prisma.technician, 'update').mockResolvedValue({ id: 'tech-1', isOnline: false } as any);

    const res = await request(app)
      .post('/api/v1/technicians/location')
      .set('Authorization', `Bearer ${techToken}`)
      .send({ latitude: 11.94, longitude: 79.81 });

    expect(res.status).toBe(200);
    expect(res.body.success).toBe(true);
    expect(res.body.data.isOnline).toBe(false);
    expect(techUpdateSpy).toHaveBeenCalledWith({
      where: { id: 'tech-1' },
      data: { isOnline: false, isAvailable: false }
    });
  });

  it('GET /api/v1/attendance/cron/auto-close executes autoCloseExpiredShifts safely', async () => {
    jest.spyOn(prisma.technicianAttendance, 'findMany').mockResolvedValue([]);

    const res = await request(app).get('/api/v1/attendance/cron/auto-close');

    expect(res.status).toBe(200);
    expect(res.body.success).toBe(true);
    expect(res.body.data.closedSessionIds).toEqual([]);
  });
});
