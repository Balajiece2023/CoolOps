import { prisma } from '../prisma';

// India Standard Time (IST = UTC+05:30)
const IST_OFFSET_MINUTES = 330;
const IST_OFFSET_MS = IST_OFFSET_MINUTES * 60 * 1000;

// Default daily auto clock-out hour in IST (20:00 = 8:00 PM)
export const AUTO_CLOCK_OUT_HOUR_IST = 20;
export const AUTO_CLOCK_OUT_NOTE = '[Auto clocked out at 8:00 PM IST]';

export interface IstWallClockParts {
  year: number;
  month: number; // 0-indexed (0..11)
  day: number;
  hour: number;
  minute: number;
  second: number;
}

/**
 * Extracts IST (UTC+05:30) calendar & wall-clock components deterministically
 * regardless of the host OS / container timezone.
 */
export function getIstWallClockParts(date: Date): IstWallClockParts {
  const istShifted = new Date(date.getTime() + IST_OFFSET_MS);
  return {
    year: istShifted.getUTCFullYear(),
    month: istShifted.getUTCMonth(),
    day: istShifted.getUTCDate(),
    hour: istShifted.getUTCHours(),
    minute: istShifted.getUTCMinutes(),
    second: istShifted.getUTCSeconds()
  };
}

/**
 * Returns a Date representing 00:00:00.000Z of the IST calendar date (YYYY-MM-DD),
 * matching the date bucket convention used by TechnicianAttendance.date.
 */
export function getIstDateBucket(date: Date = new Date()): Date {
  const { year, month, day } = getIstWallClockParts(date);
  return new Date(Date.UTC(year, month, day, 0, 0, 0, 0));
}

/**
 * Returns the UTC start and exclusive end instants for the IST calendar day of `date`.
 */
export function getIstDayUtcBounds(date: Date = new Date()): { startUtc: Date; endUtc: Date } {
  const { year, month, day } = getIstWallClockParts(date);
  const startUtc = new Date(Date.UTC(year, month, day, 0, 0, 0, 0) - IST_OFFSET_MS);
  const endUtc = new Date(startUtc.getTime() + 24 * 60 * 60 * 1000);
  return { startUtc, endUtc };
}

/**
 * Computes the default auto clock-out UTC instant for a session that started at `clockInAt`:
 * - If `clockInAt` is before 8:00 PM IST of its shift day, cutoff is 8:00 PM IST of that same day.
 * - If `clockInAt` is at or after 8:00 PM IST (technician clocked in again to extend work),
 *   today's 8:00 PM cutoff does not apply; fallback cutoff becomes the next day's 8:00 PM IST
 *   unless manually clocked out by the technician or Admin earlier.
 */
export function getAutoClockOutCutoff(clockInAt: Date): Date {
  const { year, month, day } = getIstWallClockParts(clockInAt);
  const sameDay8PmUtc = new Date(
    Date.UTC(year, month, day, AUTO_CLOCK_OUT_HOUR_IST, 0, 0, 0) - IST_OFFSET_MS
  );

  if (clockInAt.getTime() < sameDay8PmUtc.getTime()) {
    return sameDay8PmUtc;
  }

  return new Date(sameDay8PmUtc.getTime() + 24 * 60 * 60 * 1000);
}

export interface AutoCloseResult {
  closedSessionIds: string[];
  affectedTechnicianIds: string[];
}

/**
 * Closes any open attendance sessions whose 8:00 PM IST cutoff has already passed,
 * calculates exact duration from clockInAt -> 8:00 PM IST, and marks affected technicians offline
 * if they have no remaining open shift sessions.
 */
export async function autoCloseExpiredShifts(options?: {
  technicianId?: string;
  now?: Date;
}): Promise<AutoCloseResult> {
  const now = options?.now ?? new Date();
  const closedSessionIds: string[] = [];
  const affectedTechSet = new Set<string>();

  try {
    const openSessions = await prisma.technicianAttendance.findMany({
      where: {
        clockOutAt: null,
        ...(options?.technicianId ? { technicianId: options.technicianId } : {})
      },
      orderBy: { clockInAt: 'asc' }
    });

    for (const session of openSessions) {
      const clockInAt = new Date(session.clockInAt);
      const cutoff = getAutoClockOutCutoff(clockInAt);

      if (now.getTime() < cutoff.getTime()) {
        continue;
      }

      const diffMs = Math.max(0, cutoff.getTime() - clockInAt.getTime());
      const totalMinutes = Math.max(1, Math.round(diffMs / (1000 * 60)));
      const updatedNotes = session.notes
        ? `${session.notes}; ${AUTO_CLOCK_OUT_NOTE}`
        : AUTO_CLOCK_OUT_NOTE;

      // Atomic conditional update prevents double-closing under concurrent requests or timer ticks
      const updateRes = await prisma.technicianAttendance.updateMany({
        where: {
          id: session.id,
          clockOutAt: null
        },
        data: {
          clockOutAt: cutoff,
          totalMinutes,
          notes: updatedNotes
        }
      });

      if (updateRes.count > 0) {
        closedSessionIds.push(session.id);
        affectedTechSet.add(session.technicianId);
      }
    }

    for (const techId of affectedTechSet) {
      const remainingOpenCount = await prisma.technicianAttendance.count({
        where: {
          technicianId: techId,
          clockOutAt: null
        }
      });

      if (remainingOpenCount === 0) {
        await prisma.technician.update({
          where: { id: techId },
          data: {
            isOnline: false,
            isAvailable: false
          }
        }).catch(() => {});
      }
    }

    if (closedSessionIds.length > 0) {
      console.log(`[AutoClockOut] Closed ${closedSessionIds.length} shift(s) at 8:00 PM IST cutoff`);
    }
  } catch (err) {
    console.error('[AutoClockOut] Non-fatal error while checking expired shifts:', err);
  }

  return {
    closedSessionIds,
    affectedTechnicianIds: Array.from(affectedTechSet)
  };
}
