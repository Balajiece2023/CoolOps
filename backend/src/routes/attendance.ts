import { Router, Request, Response } from 'express';
import { z } from 'zod';
import { prisma } from '../prisma';
import { authenticate, authorize } from '../middleware/auth';
import { Role } from '@prisma/client';
import {
  AUTO_CLOCK_OUT_NOTE,
  autoCloseExpiredShifts,
  getIstDateBucket,
  getIstDayUtcBounds
} from '../services/attendanceAutoCloseService';
import {
  buildAttendanceCsv,
  buildTechnicianTotals,
  generateAttendancePdfReport
} from '../services/attendanceReportExportService';

export const attendanceRouter = Router();

// 0. Vercel Cron Trigger for Daily 8:00 PM IST Auto Clock-Out (runs unauthenticated or with CRON_SECRET)
attendanceRouter.get('/cron/auto-close', async (req: Request, res: Response) => {
  if (process.env.CRON_SECRET && req.headers.authorization !== `Bearer ${process.env.CRON_SECRET}`) {
    return res.status(401).json({ success: false, error: { code: 'UNAUTHORIZED', message: 'Invalid cron secret' } });
  }
  const result = await autoCloseExpiredShifts();
  return res.json({
    success: true,
    message: `Auto clock-out check completed (${result.closedSessionIds.length} shift(s) closed).`,
    data: result
  });
});

attendanceRouter.use(authenticate);

// 1. Clock In (Technician) - Supports multiple shift sessions per day (including post-8PM extensions)
attendanceRouter.post('/clock-in', async (req: Request, res: Response) => {
  const user = req.user!;
  if (!user.technicianId) {
    return res.status(403).json({ success: false, error: { code: 'FORBIDDEN', message: 'User is not linked to a technician profile' } });
  }

  const { latitude, longitude, notes } = req.body;
  const now = new Date();
  const todayBucket = getIstDateBucket(now);

  try {
    // Close any previous shift whose 8:00 PM IST cutoff has already passed
    await autoCloseExpiredShifts({ technicianId: user.technicianId, now });

    // Check if there is still an active unclosed session (current pre-8PM shift or active extension shift)
    const existingActive = await prisma.technicianAttendance.findFirst({
      where: {
        technicianId: user.technicianId,
        clockOutAt: null
      },
      orderBy: { clockInAt: 'desc' }
    });

    if (existingActive) {
      return res.status(200).json({
        success: true,
        message: 'Active shift session is already running.',
        data: existingActive
      });
    }

    const attendance = await prisma.$transaction(async (tx) => {
      // Create new attendance session
      const record = await tx.technicianAttendance.create({
        data: {
          technicianId: user.technicianId!,
          date: todayBucket,
          clockInAt: now,
          clockInLatitude: latitude,
          clockInLongitude: longitude,
          notes
        }
      });

      // Mark technician as online and activate GPS tracking
      await tx.technician.update({
        where: { id: user.technicianId! },
        data: {
          isOnline: true,
          isAvailable: true,
          currentLatitude: latitude ?? undefined,
          currentLongitude: longitude ?? undefined,
          lastLocationAt: latitude && longitude ? new Date() : new Date()
        }
      });

      if (latitude && longitude) {
        await tx.technicianLocationLog.create({
          data: {
            technicianId: user.technicianId!,
            latitude,
            longitude
          }
        });
      }

      return record;
    });

    return res.status(201).json({
      success: true,
      message: 'Clocked in successfully. GPS tracking is now active for your shift!',
      data: attendance
    });
  } catch (err: any) {
    return res.status(400).json({ success: false, error: { code: 'CLOCK_IN_FAILED', message: err.message } });
  }
});

// 2. Clock Out (Technician)
attendanceRouter.post('/clock-out', async (req: Request, res: Response) => {
  const user = req.user!;
  if (!user.technicianId) {
    return res.status(403).json({ success: false, error: { code: 'FORBIDDEN', message: 'User is not linked to a technician profile' } });
  }

  const { latitude, longitude, notes } = req.body;

  try {
    // Find latest active unclosed session
    const activeSession = await prisma.technicianAttendance.findFirst({
      where: {
        technicianId: user.technicianId,
        clockOutAt: null
      },
      orderBy: { clockInAt: 'desc' }
    });

    if (!activeSession) {
      return res.status(400).json({
        success: false,
        error: { code: 'NOT_CLOCKED_IN', message: 'No active clock-in session found to clock out from.' }
      });
    }

    const clockOutTime = new Date();
    const diffMs = clockOutTime.getTime() - new Date(activeSession.clockInAt).getTime();
    const totalMinutes = Math.max(1, Math.round(diffMs / (1000 * 60)));

    const attendance = await prisma.$transaction(async (tx) => {
      const record = await tx.technicianAttendance.update({
        where: { id: activeSession.id },
        data: {
          clockOutAt: clockOutTime,
          clockOutLatitude: latitude,
          clockOutLongitude: longitude,
          totalMinutes,
          notes: notes ? (activeSession.notes ? `${activeSession.notes}; ${notes}` : notes) : activeSession.notes
        }
      });

      // Mark technician as offline
      await tx.technician.update({
        where: { id: user.technicianId! },
        data: {
          isOnline: false,
          isAvailable: false
        }
      });

      return record;
    });

    return res.json({
      success: true,
      message: `Clocked out successfully. Shift session duration: ${Math.floor(totalMinutes / 60)}h ${totalMinutes % 60}m`,
      data: attendance
    });
  } catch (err: any) {
    return res.status(400).json({ success: false, error: { code: 'CLOCK_OUT_FAILED', message: err.message } });
  }
});

// 2b. Admin Clock Out (Admin / Booking Staff override for any technician)
const adminClockOutSchema = z.object({
  technicianId: z.string().min(1, 'technicianId is required'),
  clockOutAt: z.string().optional(),
  notes: z.string().optional()
});

attendanceRouter.post('/admin/clock-out', authorize(Role.ADMIN, Role.BOOKING_STAFF), async (req: Request, res: Response) => {
  const parseResult = adminClockOutSchema.safeParse(req.body);
  if (!parseResult.success) {
    return res.status(400).json({
      success: false,
      error: { code: 'VALIDATION_ERROR', message: parseResult.error.errors[0]?.message || 'Invalid input' }
    });
  }

  const { technicianId, clockOutAt, notes } = parseResult.data;

  try {
    const tech = await prisma.technician.findFirst({
      where: {
        OR: [
          { id: technicianId },
          { userId: technicianId }
        ]
      },
      include: {
        user: { select: { id: true, name: true, phone: true, email: true } }
      }
    });

    if (!tech) {
      return res.status(404).json({
        success: false,
        error: { code: 'NOT_FOUND', message: 'Technician not found' }
      });
    }

    const realTechId = tech.id;

    // Find active unclosed attendance sessions for this technician
    const activeSessions = await prisma.technicianAttendance.findMany({
      where: {
        technicianId: realTechId,
        clockOutAt: null
      },
      orderBy: { clockInAt: 'desc' }
    });

    let clockOutTime = new Date();
    if (clockOutAt) {
      const parsed = new Date(clockOutAt);
      if (isNaN(parsed.getTime())) {
        return res.status(400).json({
          success: false,
          error: { code: 'INVALID_DATE', message: 'Invalid clock-out timestamp format' }
        });
      }
      clockOutTime = parsed;
    }

    const adminUser = req.user!;
    const adminName = adminUser.email || 'Admin';
    const reasonText = notes?.trim() || 'Technician forgot to clock out';

    if (activeSessions.length === 0) {
      // No active session found; ensure technician status is marked offline
      await prisma.technician.update({
        where: { id: realTechId },
        data: {
          isOnline: false,
          isAvailable: false
        }
      });

      return res.json({
        success: true,
        message: `${tech.user.name} had no active shift session. Status set to offline.`,
        data: null
      });
    }

    const latestActive = activeSessions[0];
    const inTime = new Date(latestActive.clockInAt).getTime();

    // Ensure clock-out time is not earlier than clock-in time
    if (clockOutTime.getTime() < inTime) {
      return res.status(400).json({
        success: false,
        error: {
          code: 'INVALID_TIME',
          message: `Clock-out time cannot be earlier than clock-in time (${new Date(latestActive.clockInAt).toLocaleTimeString()})`
        }
      });
    }

    const diffMs = clockOutTime.getTime() - inTime;
    const totalMinutes = Math.max(1, Math.round(diffMs / (1000 * 60)));
    const effectiveClockOut = clockOutTime;

    const updatedNotes = latestActive.notes
      ? `${latestActive.notes}; [Admin Clock-Out by ${adminName}]: ${reasonText}`
      : `[Admin Clock-Out by ${adminName}]: ${reasonText}`;

    const attendance = await prisma.$transaction(async (tx) => {
      // Close latest active session with exact admin-chosen time and duration (no auto-cut)
      const record = await tx.technicianAttendance.update({
        where: { id: latestActive.id },
        data: {
          clockOutAt: effectiveClockOut,
          totalMinutes,
          notes: updatedNotes
        }
      });

      // Close any older dangling unclosed sessions for this technician
      for (let i = 1; i < activeSessions.length; i++) {
        const older = activeSessions[i];
        const olderInTime = new Date(older.clockInAt).getTime();
        const olderDiff = Math.max(1, Math.round((clockOutTime.getTime() - olderInTime) / (1000 * 60)));
        await tx.technicianAttendance.update({
          where: { id: older.id },
          data: {
            clockOutAt: clockOutTime,
            totalMinutes: olderDiff,
            notes: older.notes ? `${older.notes}; (Closed by Admin)` : '(Closed by Admin)'
          }
        });
      }

      // Mark technician as offline and unavailable
      await tx.technician.update({
        where: { id: realTechId },
        data: {
          isOnline: false,
          isAvailable: false
        }
      });

      return record;
    });

    try {
      await prisma.auditLog.create({
        data: {
          userId: adminUser.userId,
          action: 'ADMIN_CLOCK_OUT',
          entityType: 'TechnicianAttendance',
          entityId: latestActive.id,
          newValues: {
            technicianId: realTechId,
            technicianName: tech.user.name,
            clockOutAt: clockOutTime.toISOString(),
            totalMinutes,
            notes: updatedNotes
          }
        }
      });
    } catch (_) {
      // Non-blocking audit log
    }

    const hours = Math.floor(totalMinutes / 60);
    const mins = totalMinutes % 60;

    return res.json({
      success: true,
      message: `Successfully clocked out ${tech.user.name}. Shift session closed (${hours}h ${mins}m).`,
      data: attendance
    });
  } catch (err: any) {
    return res.status(400).json({ success: false, error: { code: 'ADMIN_CLOCK_OUT_FAILED', message: err.message } });
  }
});

// 3. Get Current Day Attendance Status & Consolidated Time
attendanceRouter.get('/today', async (req: Request, res: Response) => {
  const user = req.user!;
  if (!user.technicianId) {
    return res.status(403).json({ success: false, error: { code: 'FORBIDDEN', message: 'User is not linked to a technician profile' } });
  }

  const now = new Date();
  await autoCloseExpiredShifts({ technicianId: user.technicianId, now });

  const todayBucket = getIstDateBucket(now);
  const tomorrowBucket = new Date(todayBucket.getTime() + 24 * 60 * 60 * 1000);
  const { startUtc: istDayStart, endUtc: istDayEnd } = getIstDayUtcBounds(now);

  // Fetch today's IST sessions
  const sessions = await prisma.technicianAttendance.findMany({
    where: {
      technicianId: user.technicianId,
      OR: [
        { date: { gte: todayBucket, lt: tomorrowBucket } },
        { clockInAt: { gte: istDayStart, lt: istDayEnd } }
      ]
    },
    orderBy: { clockInAt: 'desc' }
  });

  const activeSession = sessions.find((s) => s.clockOutAt === null) || null;
  const lastAutoClosedAt8Pm =
    activeSession === null &&
    sessions.length > 0 &&
    Boolean(sessions[0].notes?.includes(AUTO_CLOCK_OUT_NOTE));

  let consolidatedMinutesToday = 0;
  for (const s of sessions) {
    if (s.totalMinutes) {
      consolidatedMinutesToday += s.totalMinutes;
    } else if (s.clockInAt && !s.clockOutAt) {
      const elapsed = Math.round((now.getTime() - new Date(s.clockInAt).getTime()) / (1000 * 60));
      consolidatedMinutesToday += Math.max(0, elapsed);
    }
  }

  return res.json({
    success: true,
    data: {
      activeSession,
      sessions,
      consolidatedMinutesToday,
      consolidatedFormatted: `${Math.floor(consolidatedMinutesToday / 60)}h ${consolidatedMinutesToday % 60}m`,
      isOnline: activeSession !== null,
      lastAutoClosedAt8Pm
    }
  });
});

// 4. Timesheet & Attendance Report with Consolidated Hours (Admin, Booking Staff & Technicians for their own timesheet)
attendanceRouter.get('/report', authorize(Role.ADMIN, Role.BOOKING_STAFF, Role.TECHNICIAN), async (req: Request, res: Response) => {
  const { startDate, endDate, format, periodLabel } = req.query;
  let technicianId = req.query.technicianId as string | undefined;

  // Technicians can only view their own attendance logs
  if (req.user!.role === Role.TECHNICIAN) {
    if (!req.user!.technicianId) {
      return res.status(403).json({ success: false, error: { code: 'FORBIDDEN', message: 'User is not linked to a technician profile' } });
    }
    technicianId = req.user!.technicianId;
  }

  // Ensure any expired shifts past their 8:00 PM IST cutoff are closed before generating the report
  await autoCloseExpiredShifts({ technicianId: technicianId ? String(technicianId) : undefined });

  const whereClause: any = {};

  if (technicianId) {
    whereClause.technicianId = String(technicianId);
  }

  if (startDate || endDate) {
    whereClause.date = {};
    if (startDate) {
      const start = new Date(String(startDate));
      if (!isNaN(start.getTime())) {
        start.setUTCHours(0, 0, 0, 0);
        whereClause.date.gte = start;
      }
    }
    if (endDate) {
      const end = new Date(String(endDate));
      if (!isNaN(end.getTime())) {
        end.setUTCHours(23, 59, 59, 999);
        whereClause.date.lte = end;
      }
    }
  }

  const logs = await prisma.technicianAttendance.findMany({
    where: whereClause,
    include: {
      technician: {
        include: {
          user: {
            select: { name: true, email: true, phone: true }
          }
        }
      }
    },
    orderBy: [{ date: 'desc' }, { clockInAt: 'desc' }]
  });

  // Calculate consolidated summary by technician & date
  const consolidatedMap: Record<string, {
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
    sessions: any[];
  }> = {};

  for (const log of logs) {
    const dateKey = log.date.toISOString().slice(0, 10);
    const key = `${log.technicianId}_${dateKey}`;

    if (!consolidatedMap[key]) {
      consolidatedMap[key] = {
        technicianId: log.technicianId,
        technicianName: log.technician.user.name,
        user: {
          name: log.technician.user.name,
          phone: log.technician.user.phone || '',
          email: log.technician.user.email || ''
        },
        phone: log.technician.user.phone || '',
        date: dateKey,
        totalMinutes: 0,
        sessionsCount: 0,
        activeSession: null,
        sessions: []
      };
    }

    const isCurrentActive = log.clockInAt && !log.clockOutAt;
    let sessionMins = log.totalMinutes || 0;
    let isPendingClockOut = false;

    if (isCurrentActive) {
      const inTime = new Date(log.clockInAt).getTime();
      const elapsed = Math.round((Date.now() - inTime) / (1000 * 60));
      // Shifts older than 16 hours or from past days require Admin to select the actual clock-out time
      isPendingClockOut = elapsed > 960;
      sessionMins = isPendingClockOut ? 0 : Math.max(1, elapsed);

      consolidatedMap[key].activeSession = {
        id: log.id,
        clockInAt: log.clockInAt,
        clockInLatitude: log.clockInLatitude,
        clockInLongitude: log.clockInLongitude,
        isPendingClockOut
      };
    }

    consolidatedMap[key].totalMinutes += sessionMins;
    consolidatedMap[key].sessionsCount += 1;
    consolidatedMap[key].sessions.push({
      id: log.id,
      clockInAt: log.clockInAt,
      clockOutAt: log.clockOutAt,
      clockInLatitude: log.clockInLatitude,
      clockInLongitude: log.clockInLongitude,
      totalMinutes: sessionMins,
      durationMinutes: sessionMins,
      isPendingClockOut,
      notes: log.notes
    });
  }

  const consolidatedList = Object.values(consolidatedMap).map((c) => {
    const hasPending = c.activeSession?.isPendingClockOut === true;
    return {
      ...c,
      isPendingClockOut: hasPending,
      consolidatedFormatted: hasPending && c.totalMinutes === 0
        ? 'Pending Clock-Out'
        : `${Math.floor(c.totalMinutes / 60)}h ${c.totalMinutes % 60}m`
    };
  });

  const technicianTotals = buildTechnicianTotals(consolidatedList);

  const totalLoggedMinutes = consolidatedList.reduce((acc, c) => acc + c.totalMinutes, 0);
  const totalTechniciansActive = consolidatedList.filter((c) => c.activeSession !== null).length;
  const totalCompletedSessions = logs.filter((l) => l.clockOutAt !== null).length;

  const startStr = startDate ? String(startDate).slice(0, 10) : undefined;
  const endStr = endDate ? String(endDate).slice(0, 10) : undefined;
  const rangeSlug = startStr && endStr ? `${startStr}_to_${endStr}` : (startStr || 'all');
  let selectedTechName: string | undefined;
  if (technicianId) {
    selectedTechName = technicianTotals[0]?.technicianName || logs[0]?.technician?.user?.name;
  }

  const exportMeta = {
    startDate: startStr,
    endDate: endStr,
    periodLabel: periodLabel ? String(periodLabel) : undefined,
    technicianName: selectedTechName
  };

  if (format === 'csv') {
    res.setHeader('Content-Type', 'text/csv; charset=utf-8');
    res.setHeader('Content-Disposition', `attachment; filename="attendance_${rangeSlug}.csv"`);
    return res.send(buildAttendanceCsv(logs, technicianTotals, exportMeta));
  }

  if (format === 'pdf') {
    return generateAttendancePdfReport({
      res,
      logs,
      technicianTotals,
      summary: {
        totalLoggedMinutes,
        totalTechniciansActive,
        totalCompletedSessions
      },
      metadata: exportMeta,
      filename: `attendance_report_${rangeSlug}.pdf`
    });
  }

  return res.json({
    success: true,
    data: {
      logs,
      consolidated: consolidatedList,
      technicianTotals,
      summary: {
        totalLoggedMinutes,
        totalTechniciansActive,
        totalCompletedSessions,
        totalTechniciansCount: technicianTotals.length
      }
    }
  });
});
