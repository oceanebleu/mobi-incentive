// ─────────────────────────────────────────────────────────────
// GET  /api/payroll/creative-lab — 전체 조회 (월별 화면에서 함께 노출)
// POST /api/payroll/creative-lab — 신규 batch 저장
//   body: { team_name?, pay_date, pool, members: [{ member_name, amount }] }
//     team_name 미지정 시 'Creative.Lab' (기존 호출 호환)
//   amount = pool × contribution / 100 으로 서버에서 자동 계산
// ─────────────────────────────────────────────────────────────

import { NextResponse } from 'next/server';
import { getServerSession } from 'next-auth';
import { authOptions } from '@/lib/authOptions';
import { canAccessApp, canViewPayroll, type UserRole } from '@/lib/roles';
import { getSupabaseAdmin } from '@/lib/supabase-server';

export const dynamic = 'force-dynamic';
export const revalidate = 0;
export const fetchCache = 'force-no-store';

const NO_CACHE = {
  'Cache-Control': 'no-store, no-cache, must-revalidate, max-age=0',
  Pragma: 'no-cache',
  Expires: '0',
};

export async function GET() {
  // 대시보드·개인별 지급 관리에서 Creative.Lab 실지급 합계로 파싱하므로
  // 앱 접근 가능한 모든 역할(EXEC·ADMIN·PAYROLL)이 GET 가능해야 함.
  // 입력(POST)·삭제는 payroll 권한 그대로 유지.
  const session = await getServerSession(authOptions);
  const role = (session?.user as any)?.role as UserRole | undefined;
  if (!canAccessApp(role)) {
    return NextResponse.json({ error: 'forbidden' }, { status: 403, headers: NO_CACHE });
  }
  const supabase = getSupabaseAdmin();
  const { data, error } = await supabase
    .from('creative_lab_payouts')
    .select('*')
    .order('pay_date', { ascending: false });
  if (error) {
    return NextResponse.json({ error: error.message }, { status: 500, headers: NO_CACHE });
  }
  return NextResponse.json({ items: data ?? [] }, { headers: NO_CACHE });
}

export async function POST(req: Request) {
  const session = await getServerSession(authOptions);
  const role = (session?.user as any)?.role as UserRole | undefined;
  if (!canViewPayroll(role)) {
    return NextResponse.json({ error: 'forbidden' }, { status: 403, headers: NO_CACHE });
  }

  let body: any;
  try {
    body = await req.json();
  } catch {
    return NextResponse.json({ error: 'invalid body' }, { status: 400, headers: NO_CACHE });
  }

  const teamName: string = (body?.team_name ?? 'Creative.Lab').toString().trim() || 'Creative.Lab';
  const payDate: string = (body?.pay_date ?? '').toString().trim();
  const members: any[] = Array.isArray(body?.members) ? body.members : [];

  if (!/^\d{4}-\d{2}-\d{2}$/.test(payDate)) {
    return NextResponse.json({ error: '지급일(YYYY-MM-DD)이 필요합니다.' }, { status: 400, headers: NO_CACHE });
  }
  if (members.length === 0) {
    return NextResponse.json({ error: '멤버를 최소 1명 입력해 주세요.' }, { status: 400, headers: NO_CACHE });
  }

  // 입력 정제 — 이름 + 금액 직접 입력
  const cleaned = members
    .map((m: any) => {
      const name = String(m?.member_name ?? '').trim();
      const amount = Number(m?.amount ?? 0);
      if (!name || !Number.isFinite(amount) || amount <= 0) return null;
      return { name, amount: Math.round(amount) };
    })
    .filter((r): r is { name: string; amount: number } => r !== null);

  if (cleaned.length === 0) {
    return NextResponse.json({ error: '유효한 멤버가 없습니다.' }, { status: 400, headers: NO_CACHE });
  }

  // DB 호환: pool = 합계, contribution = amount/pool*100 (자동) 으로 채워 저장
  const pool = cleaned.reduce((s, m) => s + m.amount, 0);
  const rows = cleaned.map(m => ({
    team_name: teamName,
    pay_date: payDate,
    pool,
    member_name: m.name,
    contribution: pool > 0 ? Math.round((m.amount / pool) * 10000) / 100 : 0,
    amount: m.amount,
  }));

  const supabase = getSupabaseAdmin();
  const { error } = await supabase.from('creative_lab_payouts').insert(rows);
  if (error) {
    return NextResponse.json({ error: error.message }, { status: 500, headers: NO_CACHE });
  }
  return NextResponse.json({ ok: true, inserted: rows.length }, { headers: NO_CACHE });
}
