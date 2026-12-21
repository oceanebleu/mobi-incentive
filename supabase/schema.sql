-- ─────────────────────────────────────────────────────────────
-- 사용자관리 (users) 테이블
-- information_employees 시트와 1:1 미러링 + 권한 override 컬럼
-- ─────────────────────────────────────────────────────────────

create table if not exists public.users (
  employee_id        text primary key,            -- A: 사번
  name               text not null,               -- B: 사원명
  corp_group         text,                        -- C: 법인/그룹
  affiliation1       text,                        -- D: 소속1
  affiliation2       text,                        -- E: 소속2
  status             text,                        -- F: 재직상태
  hire_date          text,                        -- G: 입사일
  last_work_date     text,                        -- H: 마지막 근무일
  resignation_date   text,                        -- I: 서류상 퇴사일
  email              text,                        -- J: 회사이메일 (소문자 저장)
  role               text not null default 'NORMAL'
                       check (role in ('EXEC','ADMIN','PAYROLL','NORMAL')),
  role_overridden    boolean not null default false,  -- true면 sync 시 role 덮어쓰지 않음
  -- PL 양식 입력 페이지 본인 인증용 고유 코드 (영문3 + 숫자2)
  -- sync 시점에 NULL이면 자동 발급 (한 번 발급되면 재발급 전까지 유지)
  access_code        text,
  synced_at          timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

-- 과거 strict 유일 인덱스가 있던 환경이면 먼저 제거 (퇴사자 동기화 충돌 원인)
drop index if exists public.users_email_lower_uidx;

-- 이메일 유일성은 "퇴사 아닌" 사람들 사이에서만 강제
-- (퇴사자 ↔ 재직자, 또는 퇴사자 ↔ 퇴사자 사이에 같은 이메일이 있어도 동기화 통과)
-- 재직자끼리 진짜 중복이면 시트에서 수정 필요
create unique index if not exists users_email_lower_active_uidx
  on public.users (lower(email))
  where email is not null and status is distinct from '퇴사';

create index if not exists users_status_idx        on public.users (status);
create index if not exists users_role_idx          on public.users (role);
create index if not exists users_affiliation2_idx  on public.users (affiliation2);

create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists users_set_updated_at on public.users;
create trigger users_set_updated_at
before update on public.users
for each row execute function public.set_updated_at();


-- ─────────────────────────────────────────────────────────────
-- 제안서 (proposals) — [RAW] 제안서 시트
-- C열(promote_to_project)이 true면 운영위원회 → projects로 승격
-- ─────────────────────────────────────────────────────────────

create table if not exists public.proposals (
  id                  bigserial primary key,
  is_archived         boolean not null default false,  -- A: 운영위원회 진행여부(상단)
  post_status         text,                            -- B: 사후처리여부 (완료/공백)
  promote_to_project  boolean not null default false,  -- C: 운영위 진행여부 = TRUE면 승격
  bidding_status      text,                            -- D: 빌딩현황 (수주성공/수주실패/검토대기/...)
  client_name         text not null,                   -- E: 광고주 (캠페인명)
  agency              text,                            -- F: 인사이즈
  submitted_at        date,                            -- G: 제출일
  pt_at               date,                            -- H: PT일
  result_at           date,                            -- I: 결과발행일
  category            text,                            -- J: 연장/신규
  team                text,                            -- K: 담당팀
  pl                  text,                            -- L: PL
  r_value             bigint,                          -- M: R값
  commission          numeric,                         -- N: 수수료
  pre_review_marked   boolean,                         -- O: 주가공제 (V 표기)
  progress_note       text,                            -- P: 진행상황
  promoted_project_id text,                            -- 승격되면 projects.id 기록
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create index if not exists proposals_promote_idx     on public.proposals (promote_to_project);
create index if not exists proposals_bidding_idx     on public.proposals (bidding_status);
create index if not exists proposals_submitted_idx   on public.proposals (submitted_at);

drop trigger if exists proposals_set_updated_at on public.proposals;
create trigger proposals_set_updated_at
before update on public.proposals
for each row execute function public.set_updated_at();


-- ─────────────────────────────────────────────────────────────
-- 프로젝트 (projects) — 수주인센티브운영관리 시트
-- ─────────────────────────────────────────────────────────────

create table if not exists public.projects (
  id                          text primary key,                -- A: PROPJ00001 등
  campaign_name               text not null,                   -- B: 광고주(캠페인명)
  committee_sheet_link        text,                            -- C: 운영위원회시트 URL
  r_value                     bigint,                          -- D
  commission                  numeric,                         -- E (0.15 = 15%)
  team                        text,                            -- F
  pl                          text,                            -- G
  submitted_at                date,                            -- H
  distributed                 boolean not null default false,  -- I: 배포진행여부
  distributed_at              date,                            -- J: 운영위 양식 배포일
  acquisition_status          text                             -- K: 프로젝트현황
                                check (acquisition_status in
                                  ('WON','LOST','CANCELLED','PENDING','REVIEWING','RESULT_PENDING')),
  pl_completed                boolean not null default false,  -- L
  fund_confirmed              boolean not null default false,  -- M: 사후확정여부
  incentive_fund              bigint not null default 0,       -- N
  first_payment_date          date,                            -- O
  first_payment_ratio         int,                             -- P (60 = 60%)
  first_payment_completed     boolean not null default false,  -- Q
  first_payment_skipped       boolean not null default false,  -- 1차 미지급(= 영영 지급되지 않을 회차)
  second_payment_date         date,                            -- R
  second_payment_ratio        int,                             -- S
  second_payment_completed    boolean not null default false,  -- T
  second_payment_skipped      boolean not null default false,  -- 2차 미지급(= 영영 지급되지 않을 회차)
  -- 수주확정일자 — PL 이 양식에서 작성하는 날짜. 1차 지급일(first_payment_date)과는 별개.
  won_date                    date,
  campaign_end_date           date,                            -- 캠페인 운영종료 예상일 (PL 작성)
  category                    text,                            -- V: 연장/신규
  -- 제품 (퍼포먼스마케팅 / AEO/GEO / 결제대행 / 옥외광고 / 네이버NOSP / 모비스트 / GPT ads)
  --   아카이브 승격 시 '수주인센티브 대상' 시트 I열에서 자동 기입.
  --   같은 광고주가 제품별로 여러 프로젝트를 갖는 경우 구분용.
  product                     text,
  note                        text,                            -- W: 지급 특이사항
  source_proposal_id          bigint,                          -- proposals.id에서 승격된 경우
  -- 인센티브 재원율 (= R값 × 수수료 × fund_rate 로 incentive_fund 자동 계산)
  --   연장 = 0.01 (1%) · 신규 = 0.02 (2%) — 수정 가능
  fund_rate                   numeric not null default 0.01,
  -- PL 작성요청 Slack DM 발송 시각 — 대시보드에 "요청완료" 타임스탬프 표시
  --   null = 아직 발송 안 됨, NOT null = 마지막 발송 시각 (재발송 시 갱신)
  pl_request_sent_at          timestamptz,
  -- 지급알림(재원확정완료 → PL DM) 발송 시각 — 프로젝트 관리에 "알림완료" 표시
  payment_notify_sent_at      timestamptz,
  -- 비딩 리뷰 (프로젝트 리뷰) 진행일 — PL 이 입력한 비딩 준비 시트의 '09 결과 분석 (ALL)' C5 셀에서 sync
  --   null = 미진행 / today > review_date → 진행완료 / today < review_date → 진행예정
  review_date                 date,
  review_synced_at            timestamptz,   -- 위 값이 마지막으로 시트에서 sync 된 시각
  review_sync_error           text,          -- 마지막 sync 시 발생한 에러 (링크 접근 실패 등)
  -- 운영위원회 결과 메모 — 관리자가 프로젝트 편집에서 작성, PL 위원회결과 화면에 노출
  committee_result            text,
  -- 수주인센티브 Slack 채널에 생성된 운영위원회 스레드
  --   · committee_thread_ts  = 스레드 루트 메시지의 ts (답글 달 때 thread_ts 로 사용)
  --   · committee_thread_url = 해당 메시지 permalink (프로젝트 상세에 '💰 위원회 스레드' 링크)
  committee_thread_ts         text,
  committee_thread_url        text,
  created_at                  timestamptz not null default now(),
  updated_at                  timestamptz not null default now()
);

-- 기존 환경에 컬럼 추가 (idempotent)
alter table public.projects add column if not exists pl_request_sent_at timestamptz;
alter table public.projects add column if not exists payment_notify_sent_at timestamptz;
alter table public.projects add column if not exists committee_result text;
alter table public.projects add column if not exists product text;
alter table public.projects add column if not exists committee_thread_ts text;
alter table public.projects add column if not exists committee_thread_url text;
alter table public.projects add column if not exists won_date date;
alter table public.projects add column if not exists review_date date;
alter table public.projects add column if not exists review_synced_at timestamptz;
alter table public.projects add column if not exists review_sync_error text;
alter table public.project_pl_forms add column if not exists bidding_review_sheet_link text;

-- 데이터 마이그레이션 — 기존 first/second_payment_date 에 저장돼 있던 PL 작성 일정 정보(수주확정일자/캠페인운영종료예상일)를
-- 새 컬럼으로 복제. 새 컬럼이 비어있는 경우에만 복제 (이미 분리된 경우 덮어쓰지 않음).
update public.projects
   set won_date = first_payment_date
 where won_date is null and first_payment_date is not null;
update public.projects
   set campaign_end_date = second_payment_date
 where campaign_end_date is null and second_payment_date is not null;

create index if not exists projects_acquisition_idx   on public.projects (acquisition_status);
create index if not exists projects_team_idx          on public.projects (team);
create index if not exists projects_submitted_idx     on public.projects (submitted_at);
create index if not exists projects_campaign_name_idx on public.projects (campaign_name);

drop trigger if exists projects_set_updated_at on public.projects;
create trigger projects_set_updated_at
before update on public.projects
for each row execute function public.set_updated_at();


-- ─────────────────────────────────────────────────────────────
-- 프로젝트 멤버 (project_members) — 개인별 인센티브 지급액 시트
--   * member_name은 사람 이름(예: '최경원') 또는 팀계정(예: 'Creative.Lab') 둘 다 허용
--   * employee_id가 NULL이면 users 매칭 안 됨 (팀계정 또는 미등록자)
-- ─────────────────────────────────────────────────────────────

create table if not exists public.project_members (
  id                     bigserial primary key,
  project_id             text not null references public.projects(id) on delete cascade,
  member_name            text not null,
  employee_id            text references public.users(employee_id) on delete set null,
  is_team_account        boolean not null default false,  -- 'Creative.Lab' 같은 팀 계정
  contribution           numeric not null,                -- % (25.00 = 25%)
  incentive_amount       bigint not null default 0,       -- 본인분 인센티브 (member.contribution × project.incentiveFund)
  first_amount           bigint not null default 0,
  first_paid_at          date,
  second_amount          bigint not null default 0,
  second_paid_at         date,
  -- PL 양식에서 입력하는 메타
  role                   text,    -- 'PL' | 'PJ' (직책 구분)
  team_name              text,    -- '마케팅1팀' | 'Creative.Lab' 등
  duty                   text,    -- 담당 업무 상세 (정성적)
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  unique(project_id, member_name)
);

create index if not exists pm_project_idx     on public.project_members (project_id);
create index if not exists pm_employee_idx    on public.project_members (employee_id);
create index if not exists pm_member_name_idx on public.project_members (member_name);

drop trigger if exists project_members_set_updated_at on public.project_members;
create trigger project_members_set_updated_at
before update on public.project_members
for each row execute function public.set_updated_at();


-- ─────────────────────────────────────────────────────────────
-- 프로젝트 변경 이력 (project_changes)
--   * action: create | update | delete
--   * diff: jsonb — update면 { field: { old, new } }, create/delete면 full record
--   * project_id 는 nullable (프로젝트 삭제 후에도 이력 보존)
-- ─────────────────────────────────────────────────────────────

create table if not exists public.project_changes (
  id                  bigserial primary key,
  project_id          text,                            -- 삭제 후에도 텍스트로 보존
  campaign_name       text,                            -- 삭제 후에도 식별 가능하도록 스냅샷
  action              text not null
                        check (action in ('create','update','delete')),
  changed_by_email    text,
  changed_by_name     text,
  diff                jsonb,
  created_at          timestamptz not null default now()
);

create index if not exists project_changes_project_idx
  on public.project_changes (project_id);
create index if not exists project_changes_created_idx
  on public.project_changes (created_at desc);


-- ─────────────────────────────────────────────────────────────
-- 제안 자료 아카이브 (proposal_archive)
--   '수주인센티브 대상' 시트 (sheet_id: 17IBaYyBdf...) 와 동기화.
--   B열(대상여부)='대상' 인 행만 동기화 대상.
--   기회 1행 원칙 — opportunity_id(A열 기회ID) UNIQUE.
--   '운영위로 보내기' 버튼으로 projects 테이블에 신규 row 생성 (승격).
--
--   ※ 2026-11 시트 교체: 이전 '제안서.2025 Ver' (A~AI, client_name UNIQUE) 에서 전환.
--     아래 "구(舊) 시트 전용" 컬럼은 과거 데이터 보존용으로만 남아있고 더 이상 채워지지 않음.
-- ─────────────────────────────────────────────────────────────

create table if not exists public.proposal_archive (
  id                   bigserial primary key,

  -- 시트 컬럼 매핑 ('수주인센티브 대상' A ~ T)
  opportunity_id       text,                              -- A: 기회ID (upsert 키)
  needs_committee      boolean not null default false,    -- B: 대상여부 ('대상' → true)
  client_name          text not null,                     -- C: 광고주명
  category             text,                              -- D: 구분 (신규/연장)
  industry             text,                              -- E: 산업군
  teams                text[],                            -- F: 담당팀 (다중)
  pl                   text,                              -- G: PL명
  proposal_types       text[],                            -- I: 제품 (다중)
  proposal_at          date,                              -- K: 제출일
  r_value              bigint,                            -- L: 취급고 (= R값)
  commission           numeric,                           -- M: 수수료율
  expected_revenue     bigint,                            -- N: 영업수익 (수수료)
  bidding_status       text,                              -- Q: 결과 (수주성공/제안드랍/수주실패)

  -- 구(舊) '제안서.2025 Ver' 시트 전용 — 과거 데이터 보존용 (신규 sync 에서는 미사용)
  workflow_note        text,
  building_due_at      date,
  pt_at                date,
  result_at            date,
  agency               text,
  participants         text[],
  region               text,
  kpis                 text[],
  kpi_detail           text,
  media_scope          text[],
  workflow_folder      text,
  ppt_url              text,
  pdf_url              text,
  presentation_url     text,
  factbook_folder      text,
  rfp_folder           text,
  mix_folder           text,
  pre_review_marked    boolean,
  strategy_note        text,
  planning_note        text,
  coaching_done        boolean,
  coaching_at          text,
  coaching_note        text,

  -- 승격 트래킹
  promoted_project_id  text references public.projects(id) on delete set null,
  promoted_at          timestamptz,
  promoted_by_email    text,
  promoted_by_name     text,

  -- 수동 '이미 생성됨' 표시 (다른 경로로 이미 프로젝트화되어 운영위 등록 불필요한 건)
  marked_existing          boolean not null default false,
  marked_existing_at       timestamptz,
  marked_existing_by_email text,
  marked_existing_by_name  text,

  -- 시스템
  synced_at            timestamptz not null default now(),
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now()
);

-- ── 기존 DB 마이그레이션 (신규 시트 전환) ──────────────────────
--   이미 테이블이 존재하는 환경에서는 아래 3줄이 실제 변경을 수행한다.
alter table public.proposal_archive
  add column if not exists opportunity_id text;
-- 광고주 1행 제약 해제 (한 광고주가 여러 기회를 가질 수 있음)
alter table public.proposal_archive
  drop constraint if exists proposal_archive_client_name_key;
-- upsert(on conflict) 대상 — 부분 인덱스가 아닌 전체 unique 여야 추론됨
create unique index if not exists proposal_archive_opportunity_id_key
  on public.proposal_archive (opportunity_id);

create index if not exists proposal_archive_needs_committee_idx
  on public.proposal_archive (needs_committee);
create index if not exists proposal_archive_client_name_idx
  on public.proposal_archive (client_name);
create index if not exists proposal_archive_bidding_status_idx
  on public.proposal_archive (bidding_status);
create index if not exists proposal_archive_promoted_idx
  on public.proposal_archive (promoted_project_id);

drop trigger if exists proposal_archive_set_updated_at on public.proposal_archive;
create trigger proposal_archive_set_updated_at
before update on public.proposal_archive
for each row execute function public.set_updated_at();

-- ─────────────────────────────────────────────────────────────
-- PL 작성 양식 (project_pl_forms) — 운영위원회 양식의 9가지 판단 사유 + 위원회 구성
-- 멤버 기여도는 project_members 테이블에 그대로 들어감.
-- ─────────────────────────────────────────────────────────────
create table if not exists public.project_pl_forms (
  project_id text primary key references public.projects(id) on delete cascade,
  -- 판단 사유 (자유 텍스트 정성적 의견) — 새 양식에서는 의견란으로 사용
  profit_judgment       text,    -- (구) 이익율 — 더 이상 UI에서 사용 안 함, 데이터 보존용
  commission_judgment   text,    -- (구) 수수료 — 더 이상 UI에서 사용 안 함, 데이터 보존용
  client_importance     text,    -- 고객 중요도 — 정성적 의견
  rfp_route             text,    -- 세일즈 케이스 (RFP 수취 루트) — 정성적 의견
  prep_effort           text,    -- 사전 작업 정도 — 정성적 의견
  bidding_difficulty    text,    -- 비딩 난이도 — 정성적 의견
  proposal_resource     text,    -- 제안 리소스 — 정성적 의견
  external_expert       text,    -- 외부 전문가풀 — 정성적 의견
  stop_risk             text,    -- 실집행 가능성 — 정성적 의견
  -- 케이스 선택값 (정형 데이터)
  client_importance_case    smallint,  -- 1 ~ 2
  rfp_route_case            smallint,  -- 1 ~ 5
  prep_effort_case          smallint,  -- 1 ~ 3
  bidding_difficulty_case   smallint,  -- 1 ~ 3
  proposal_resource_case    smallint,  -- 1 ~ 3
  external_expert_case      text,      -- '해당없음' | '해당됨'
  stop_risk_case            smallint,  -- 1 ~ 3
  -- 총 예산 및 수수료 위원회 참고 메모
  budget_note text,
  -- ⑥ 비딩 준비 시트 링크 — PL 이 프로젝트 리뷰 시트(복제본) URL 입력
  --   프로젝트 상세 상단에 링크로 노출 + 이 시트의 '09 결과 분석 (ALL)' C5 셀에서 리뷰 진행일 자동 조회.
  bidding_review_sheet_link text,
  -- 위원회 구성 (현 정책상 부문대표=이광수 · C.O1=안민혁 고정 — 컬럼은 향후 변경 대비 보존)
  committee_division_head text,
  committee_co1           text,
  -- 작성 추적
  submitted_at      timestamptz,
  last_saved_at     timestamptz not null default now(),
  last_saved_by_emp text,
  last_saved_by_name text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

drop trigger if exists project_pl_forms_set_updated_at on public.project_pl_forms;
create trigger project_pl_forms_set_updated_at
before update on public.project_pl_forms
for each row execute function public.set_updated_at();

-- ─────────────────────────────────────────────────────────────
-- Creative.Lab 수주인센티브 (creative_lab_payouts)
-- 팀 계정 풀이 모이는 캠페인 — 멤버별 기여도 별도 수동 입력
--   · 한 batch = 같은 pay_date 안에서 같은 pool 을 공유하는 멤버들의 row 묶음
--   · amount = pool × contribution / 100 (저장 시점에 계산해서 함께 저장)
-- ─────────────────────────────────────────────────────────────
create table if not exists public.creative_lab_payouts (
  id            bigserial primary key,
  -- 팀 계정 이름 — 'Creative.Lab' | 'AI Tech Lab' 등.
  --   project_members.member_name(is_team_account=true) 과 같은 값을 쓴다.
  team_name     text not null default 'Creative.Lab',
  pay_date      date not null,
  pool          bigint not null,
  member_name   text not null,
  contribution  numeric not null,
  amount        bigint not null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create index if not exists clp_pay_date_idx on public.creative_lab_payouts (pay_date);
create index if not exists clp_team_idx on public.creative_lab_payouts (team_name);

-- 기존 환경에 컬럼 추가 (idempotent)
alter table public.creative_lab_payouts
  add column if not exists team_name text not null default 'Creative.Lab';

drop trigger if exists creative_lab_payouts_set_updated_at on public.creative_lab_payouts;
create trigger creative_lab_payouts_set_updated_at
before update on public.creative_lab_payouts
for each row execute function public.set_updated_at();
