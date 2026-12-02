# WeCare Task — Korean Student Visa Consultancy PMS & Task Manager

> **Centralized Project Management System** for South Korean university admissions, D-2 / D-4 student visa processing, physical document handovers, apostille verification, DHL/EMS/FedEx courier tracking, and team task orchestration — backed by SQLite and two-way Google Sheets synchronization.

---

## ✨ Feature Overview

### 📊 Executive Dashboard (`/`)
- **8-Stage Clickable Visa Funnel**: Interactive pipeline breakdown (`1. Document Prep` → `2. Apostille & Notarization` → `3. University Submitted` → `4. Admission Granted` → `5. Tuition Paid` → `6. CoA Received` → `7. Embassy Visa Filing` → `8. Visa Issued`) — clicking any stage jumps directly to `/students?stage=...`.
- **Operational KPIs & Workload**: Live metrics across active dossiers, intake quotas, pending handovers, university deadlines, and team workload split (`Admission Team` / `Counseling Team`).
- **Task Command Widgets**: Daily completion progress, inline quick-add bar, `OverdueTasksWidget`, `UpcomingDeadlinesWidget`, `WeeklyCompletionTrend` (Recharts), and connected Google Sheet summary.

### ☀️ Today Focus Workspace (`/my-day` / `/today`)
- **Focused Daily Briefing**: Uncluttered header with live completion count, progress indicator, and quick `+ New Task` modal trigger.
- **Streamlined Controls**: Inline 1-line quick add with priority selector, segmented tabs (`Today`, `Overdue`, `Completed`), priority filter, and multi-select bulk actions.
- **Compact Task Cards (`TaskCard`)**: Clean circular completion toggle, priority/category/deadline summary, hover-revealed quick tools (`+1 day`, edit, duplicate, delete, reorder), and expandable notes/audit details.
- **Operations Pulse & Tomorrow Preview**: Live counts for pending document handovers, Embassy Visa Filing cases, upcoming intake/university deadlines, and tomorrow's schedule with 1-click **Move to Today**.

### 📅 Unified Calendar (`/calendar?view=list|month`)
- **List & Month Views**: Persistent view switching via URL query params (`?view=list` or `?view=month`), shared priority/category/status filters, and overdue/today/upcoming metrics.
- **Drag-to-Reschedule**: Drag tasks from the selected-day agenda panel directly onto any day cell in the Month grid to reschedule and sync immediately to SQLite and Google Sheets.
- **Bulk Task Actions**: Multi-select checkboxes with `BulkTaskActionBar` to bulk-complete, postpone (`+1 Day` / `Move to Today`), or reassign tasks to another team member.

### ✅ Team Task Management (`/all-tasks`) & Completed Archive (`/completed`)
- **Role-Aware Views**: Filter by `All`, `Admission Team`, `Counseling Team`, `My Tasks`, `Current`, `Previous`, `Completed`, and `Overdue`.
- **Sorting & Filtering**: 250ms debounced search, category/priority filters, and sorting by **Deadline**, **Priority**, or **Creation Date** (ascending/descending) with 25-item pagination.
- **Multi-Mode Assignment**: Assign tasks to a single consultant, multiple team members, or an entire team, with optional student/project/university links and subtasks.

### 👨‍🎓 Student Dossiers (`/students`, `/students?stage=...&id=...`)
- Full student records: passport details, degree level (`D-4-1`, `D-2-2`, `D-2-3`, `D-2-4`, `D-2-6`), visa type (`D-2` / `D-4`), intake term, and assigned consultant.
- Per-student document checklist (`Pending → Collected → Notarized → Apostilled → Verified`) and courier tracking (`DHL Express`, `EMS`, `FedEx`).
- Shareable deep-linked URLs (`/students?id=STU-...`) that open directly to the student dossier modal.

### 📁 Intake Campaigns & Workspace (`/projects`, `/projects?id=...`)
- Manage intake projects linked to partner universities, target quotas, deadlines, and assigned consultants.
- Dedicated **Intake Workspace** (`IntakeWorkspaceView`) featuring an 11-stage student application tracker (`Student Registered` → `CoA Received`), document readiness percentages, campaign tasks, and activity logs.

### 🎓 Korean University Directory (`/universities`, `/universities?id=...`)
- Partner directory (SNU, Yonsei, Korea University, KAIST, SKKU, and more) with TOPIK/IELTS requirements, bank balance thresholds, and verification status.
- Deep-linked university detail view covering **Degree Programs**, **Admission Intakes**, **Refund Policies**, **Bank Accounts**, and **Document Libraries** with direct student application prefill.

### 📂 Physical Document Handover & Acknowledgement (`/document-handover`)
- Role-specific **Counselor** and **Admission** dashboards for physical document packets and seal numbers.
- Acknowledgement workflow (`Pending Receipt → Accepted / Partially Received / Disputed / Follow-up Delivered`) with follow-up delivery batches.
- Document request queue from Admission Managers to Counselors.
- **Immutable Audit Trail**: `handover_events` and `document_handovers` are protected by SQLite database triggers so records cannot be modified or deleted after creation.

### 🔄 Google Sheets Two-Way Sync (`/sheets-connection`)
- Bi-directional task synchronization via **Google Sheets API v4 + Google OAuth 2.0** (plus local SQLite & workspace store fallback).
- Zero-duplicate reconciliation by `Task ID` and `Last Updated`, offline mutation queue with automatic recovery on reconnect, and CSV import/export.
- Dedicated `sheets_sync_queue` outbox processor for document handover records (`Counselor`, `Receiver`, and `Master` tabs).

### 🔍 Global Command Search & Real-Time Notifications
- **Global Search Bar**: Instant debounced search across Tasks, Students, Universities, and Intake Campaigns with scope filter tabs and keyboard navigation.
- **SSE Push Notifications**: Live Server-Sent Events (`/api/notifications/stream`) feeding the `NotificationDrawer` and toast alerts with optional Web Audio chimes.

### 🌗 Light & Neutral Charcoal Dark Theme
- Dedicated **Light / Dark** toggle powered by `@animate-ui/buttons-theme-toggler` in the top bar and synced with Settings (`localStorage` + synchronous pre-paint script in `index.html` to prevent flash of wrong theme).
- Smooth animated sidebar (`SidebarNav`), sliding segmented tabs (`RoundedSlidingTabs`), animated Lucide icons (`@animate-ui/icons`), and morphing select menus (`MorphSelect`) with a 2-second mouse-leave auto-close and gentle spring return motion.

---

## 🏗️ Tech Stack

| Layer | Technology |
|---|---|
| **Frontend** | React 19 + TypeScript |
| **Styling** | Tailwind CSS v4 (`@tailwindcss/vite`, `@custom-variant dark`) |
| **Motion & UI** | `motion` (`motion/react`), `@animate-ui/react`, `motion-brew`, `shadcn`, `lucide-react`, `@astryxdesign/core` |
| **Charts** | Recharts (split into dedicated `recharts-vendor` chunk) |
| **Backend** | Express.js running via `tsx server.ts` (serves Vite middleware in dev & static `dist/` in prod) |
| **Database** | SQLite via `better-sqlite3` (WAL mode, foreign keys, immutability triggers) |
| **Sheets Sync** | Google Identity Services (OAuth 2.0) + Google Sheets API v4 |
| **Build Tool** | Vite 8 with Rollup `manualChunks` (`react-vendor`, `recharts-vendor`, `icons-vendor`) |
| **Desktop** | Electron (`electron/main.cjs`, optional Windows `.exe` build) |

---

## 🚀 Getting Started

### Prerequisites
- **Node.js** 18+
- **npm** 10+
- Optional: A Google Cloud project with **Google Sheets API** and **Google Drive API** enabled for live OAuth spreadsheet sync

### 1. Install Dependencies

```bash
npm install
```

### 2. Configure Environment Variables

```bash
cp .env.example .env
```

Available variables in `.env.example`:

```env
GEMINI_API_KEY="MY_GEMINI_API_KEY"
APP_URL="MY_APP_URL"
```

For local development, set `APP_URL="http://localhost:3000"`.

### 3. Run the Development Server

```bash
npm run dev
```

The Express + Vite server starts on **http://localhost:3000** (`tsx server.ts`).  
On first run, `data/consultancy_pms.sqlite` is automatically initialized and seeded with partner universities, intakes, intake projects, team members, student dossiers, and sample tasks.

### 4. Build, Lint & Start Production

```bash
# TypeScript check
npm run lint

# Production Vite build
npm run build

# Run production server (port 3000)
npm start
```

### 5. Package as Windows Desktop App (Optional)

```bash
npx electron-builder --win --x64
```

See [GOOGLE_SHEETS_AND_WINDOWS_SETUP.md](./GOOGLE_SHEETS_AND_WINDOWS_SETUP.md) for detailed Google Cloud OAuth and Windows packaging instructions.

---

## 📁 Project Structure

```
.
├── server/
│   ├── db.ts                         # SQLite schema, migrations, triggers, and seed data
│   ├── handoverService.ts            # Physical document handover & request business logic
│   └── sheetsQueue.ts                # Google Sheets handover outbox queue processor
├── src/
│   ├── App.tsx                       # Root shell, deep-link URL router, SWR state, theme sync
│   ├── index.css                     # Tailwind v4 tokens (Light & Neutral Charcoal Dark)
│   ├── animations/                   # Shared animation duration & easing tokens
│   ├── components/
│   │   ├── ExecutiveDashboard.tsx    # 8-stage clickable visa funnel, KPIs, workload
│   │   ├── TodayView.tsx             # Focused Today workspace & Operations Pulse rail
│   │   ├── CalendarView.tsx          # Unified List & Month calendar with drag-to-reschedule
│   │   ├── TeamTaskManagementView.tsx# Team task grid, sorting, filters, bulk assignment
│   │   ├── TaskCard.tsx              # Compact, expandable task row with hover tools
│   │   ├── BulkTaskActionBar.tsx     # Multi-select bulk complete, postpone, and reassign
│   │   ├── StudentDossierList.tsx    # Student CRM & visa stage cohort filtering
│   │   ├── StudentDossierModal.tsx   # Student details, checklist & courier tracking
│   │   ├── IntakeProjectsView.tsx    # Intake campaigns overview
│   │   ├── IntakeWorkspaceView.tsx   # 11-stage intake application & readiness workspace
│   │   ├── UniversityDirectoryView.tsx
│   │   ├── UniversityDetailsView.tsx # Programs, intakes, refund policies, bank details, docs
│   │   ├── DocumentHandoverView.tsx  # Counselor & Admission handover dashboards
│   │   ├── GoogleSheetsPanel.tsx     # OAuth setup, sheet selector, live grid & sync logs
│   │   ├── GlobalSearchBar.tsx       # Cross-entity command search dropdown
│   │   ├── NotificationDrawer.tsx    # Live SSE notification drawer
│   │   ├── RoleSwitcherBar.tsx       # Persona switcher (Admission Manager / Consultant)
│   │   ├── SettingsView.tsx          # System, admissions, sync, backup & diagnostics
│   │   ├── sidebar-nav.tsx           # Animated collapsible sidebar navigation
│   │   ├── ErrorBoundary.tsx         # Runtime fallback boundary & state reset
│   │   ├── animate-ui/               # Animated Lucide icons & theme toggler
│   │   ├── animations/               # Page, tab, modal, collapse & dropdown transitions
│   │   ├── intake-workspace/         # Intake workspace sub-panels
│   │   └── ui/                       # MorphSelect, RoundedSlidingTabs, MotionButton
│   ├── services/
│   │   ├── googleSheetsService.ts    # Google Sheets API v4 client, CSV & deduplication
│   │   └── pmsService.ts             # REST & SSE client for PMS APIs
│   ├── types/
│   │   ├── task.ts                   # Task, settings, widget & sync types
│   │   └── pms.ts                    # Student, university, intake & handover types
│   └── utils/
│       ├── calendarStats.ts          # Calendar & deadline badge calculations
│       ├── dateUtils.ts              # Local ISO date math & urgency helpers
│       ├── soundUtils.ts             # Web Audio chime synthesis
│       └── useDebounce.ts            # Debounced input hook
├── electron/
│   └── main.cjs                      # Electron desktop main process
├── tests/
│   └── handoverBackend.test.ts       # Backend handover workflow tests
├── data/                             # Runtime SQLite database & backups
├── server.ts                         # Express API, SSE stream & Vite/static server
├── vite.config.ts                    # Vite 8 & Rollup manualChunks config
├── metadata.json                     # App metadata & capabilities
└── .env.example                      # Environment variable template
```

---

## 🔄 Google Sheets Sync Schema

The task sync engine reconciles rows using these 12 columns:

| Task ID | Task Title | Description | Category | Priority | Task Date | Deadline | Status | Created At | Completed At | Notes | Last Updated |

---

## 🗄️ SQLite Database Tables (`server/db.ts`)

| Table | Purpose |
|---|---|
| `users` | Team members (`Admission_Manager` & `Consultant`) |
| `universities` | Partner Korean university directory |
| `admission_intakes` | University intake seasons, quotas, and deadlines |
| `university_programs` | Degree programs, tuition fees, and language requirements |
| `university_refund_policies` | Verified institution refund rules |
| `university_bank_accounts` | Verified wire/virtual tuition accounts |
| `university_documents` | Admission guidelines, circulars, and forms |
| `intake_projects` & `project_consultants` | Active intake campaigns and consultant assignments |
| `intake_student_applications` | 11-stage intake workflow state and document readiness |
| `student_applications` | Student dossiers, visa stages, checklists, and courier info |
| `tasks` | Team & personal tasks with priority, deadlines, and subtasks |
| `document_handovers` & `handover_events` | Physical handover records and immutable audit trail |
| `document_requests` | Admission-to-counselor document requests |
| `sheets_sync_queue` & `google_sheet_tab_rows` | Google Sheets outbox queue and sheet tab mirrors |
| `google_sheets_config` | Active spreadsheet/worksheet settings |
| `notifications` & `audit_logs` | Real-time notifications and system audit logs |

---

## 🎨 Theme Palette (`src/index.css`)

| Role | Light Mode | Dark Mode (Neutral Charcoal) |
|---|---|---|
| **Main Canvas** | `#F8FAFC` | `#121212` |
| **Sidebar** | `#FFFFFF` | `#161616` |
| **Card Surface** | `#FFFFFF` | `#1C1C1E` |
| **Elevated Surface** | `#F8FAFC` | `#252528` |
| **Border** | `#E2E8F0` | `#2E2E32` |
| **Primary Text** | `#0F172A` | `#ECECEE` |
| **Muted Text** | `#64748B` | `#9A9AA2` |
| **Primary Accent** | `#1E40AF` | `#4C8DF6` |
| **Success / Warning / Danger** | `#16A34A` / `#D97706` / `#DC2626` | `#34C26B` / `#F0A030` / `#EF5350` |

---

## 🧪 Tests & Verification

```bash
# Run backend handover test suite
npx tsx tests/handoverBackend.test.ts

# Strict TypeScript type check
npm run lint

# Production bundle build
npm run build
```

---

## 👥 Roles

| Role | Permissions & Responsibilities |
|---|---|
| **Admission Manager** | Manages universities, intake campaigns, team members, document requests, handover verification, backups, and all tasks |
| **Consultant** | Manages assigned student dossiers, intake checklists, physical document handovers, and assigned tasks |

---

## 📄 License

Private — WeCare Consultancy internal tooling. All rights reserved.
