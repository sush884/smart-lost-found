/**
 * Client-Side LocalStorage Store & Offline Matching Fallback
 * Ensures all flows (Report submission, Image preview, Browse, Matching, Claims, Admin)
 * continue working seamlessly if the backend REST server is offline or unconfigured.
 */

const STORAGE_KEY = 'smart_lost_found_offline_db_v1';

const SEED_CATEGORIES = [
  { id: '11111111-1111-1111-1111-111111111101', name: 'Electronics', icon: 'Smartphone' },
  { id: '11111111-1111-1111-1111-111111111102', name: 'Wallets & Money', icon: 'Wallet' },
  { id: '11111111-1111-1111-1111-111111111103', name: 'Keys & IDs', icon: 'Key' },
  { id: '11111111-1111-1111-1111-111111111104', name: 'Bags & Luggage', icon: 'Briefcase' },
  { id: '11111111-1111-1111-1111-111111111105', name: 'Books & Stationery', icon: 'BookOpen' },
  { id: '11111111-1111-1111-1111-111111111106', name: 'Clothing & Accessories', icon: 'Shirt' },
  { id: '11111111-1111-1111-1111-111111111107', name: 'Bottles & Containers', icon: 'Coffee' },
  { id: '11111111-1111-1111-1111-111111111108', name: 'Sports Equipment', icon: 'Activity' },
  { id: '11111111-1111-1111-1111-111111111109', name: 'Others', icon: 'HelpCircle' },
];

const SEED_LOCATIONS = [
  { id: '22222222-2222-2222-2222-222222222201', name: 'Central Library', zone_code: 'LIB-01' },
  { id: '22222222-2222-2222-2222-222222222202', name: 'Main Auditorium', zone_code: 'AUD-01' },
  { id: '22222222-2222-2222-2222-222222222203', name: 'Engineering Block A', zone_code: 'ENG-A' },
  { id: '22222222-2222-2222-2222-222222222204', name: 'Science Block B', zone_code: 'SCI-B' },
  { id: '22222222-2222-2222-2222-222222222205', name: 'Student Activity Center', zone_code: 'SAC-01' },
  { id: '22222222-2222-2222-2222-222222222206', name: 'Campus Cafeteria', zone_code: 'CAF-01' },
  { id: '22222222-2222-2222-2222-222222222207', name: 'Sports Complex & Ground', zone_code: 'SPT-01' },
  { id: '22222222-2222-2222-2222-222222222208', name: 'North Gate Security (Custody Desk)', zone_code: 'SEC-01' },
];

function createInitialDb() {
  const now = Date.now();
  return {
    categories: SEED_CATEGORIES,
    campus_locations: SEED_LOCATIONS,
    reports: [
      {
        id: '33333333-3333-3333-3333-333333333301',
        owner_id: '00000000-0000-0000-0000-000000000001',
        report_type: 'lost',
        title: 'Black Dell XPS 15 Laptop Sleeve',
        description_public: 'Black padded sleeve with blue zipper border and minor scratch on right corner.',
        category_id: '11111111-1111-1111-1111-111111111101',
        location_id: '22222222-2222-2222-2222-222222222201',
        category_name: 'Electronics',
        location_name: 'Central Library',
        event_at: new Date(now - 4 * 3600 * 1000).toISOString(),
        colour: 'Black',
        brand: 'Dell',
        private_notes: 'Contains a SanDisk 64GB flash drive in side pocket.',
        status: 'open',
        created_at: new Date(now - 4 * 3600 * 1000).toISOString(),
      },
      {
        id: '33333333-3333-3333-3333-333333333302',
        owner_id: '00000000-0000-0000-0000-000000000002',
        report_type: 'found',
        title: 'Found Black Dell Laptop Sleeve with Blue Trim',
        description_public: 'Turned into security desk from Central Library 2nd floor reading hall.',
        category_id: '11111111-1111-1111-1111-111111111101',
        location_id: '22222222-2222-2222-2222-222222222201',
        category_name: 'Electronics',
        location_name: 'Central Library',
        event_at: new Date(now - 3 * 3600 * 1000).toISOString(),
        colour: 'Black',
        brand: 'Dell',
        private_notes: 'SanDisk flash drive present inside pocket.',
        status: 'open',
        created_at: new Date(now - 3 * 3600 * 1000).toISOString(),
      },
    ],
    matches: [],
    claims: [],
    notifications: [],
    audit_logs: [],
  };
}

function loadDb() {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (raw) return JSON.parse(raw);
  } catch {
    // ignore corrupted storage
  }
  const initial = createInitialDb();
  saveDb(initial);
  return initial;
}

function saveDb(db) {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(db));
  } catch {
    // ignore quota errors
  }
}

function getCurrentUser() {
  try {
    const saved = localStorage.getItem('smart_lost_found_demo_user');
    if (saved) return JSON.parse(saved);
  } catch {
    // ignore
  }
  return {
    id: '00000000-0000-0000-0000-000000000001',
    email: 'student@campus.edu',
    display_name: 'Alex Johnson (Student)',
    role: 'student',
    department: 'Computer Science',
  };
}

function enrichReport(db, rep) {
  const cat = db.categories.find((c) => c.id === rep.category_id);
  const loc = db.campus_locations.find((l) => l.id === rep.location_id);
  return {
    ...rep,
    categories: { name: rep.category_name || cat?.name || 'General', icon: cat?.icon || 'Tag' },
    campus_locations: {
      name: rep.location_name || loc?.name || 'Campus Zone',
      zone_code: loc?.zone_code || (rep.location_name ? 'CUSTOM' : 'Z-01'),
    },
    images: rep.imageUrl ? [{ id: `img-${rep.id}`, signedUrl: rep.imageUrl }] : [],
  };
}

function tokenize(text) {
  if (!text) return [];
  return text.toLowerCase().replace(/[^a-z0-9\s]/g, ' ').split(/\s+/).filter((w) => w.length > 2);
}

function textSimilarity(t1, t2) {
  const s1 = new Set(tokenize(t1));
  const s2 = new Set(tokenize(t2));
  if (s1.size === 0 || s2.size === 0) return 0;
  let inter = 0;
  for (const t of s1) if (s2.has(t)) inter++;
  const union = new Set([...s1, ...s2]).size;
  return union === 0 ? 0 : inter / union;
}

function compareReports(lost, found) {
  const cat1 = (lost.category_name || '').toLowerCase();
  const cat2 = (found.category_name || '').toLowerCase();
  const categoryScore =
    lost.category_id && found.category_id
      ? lost.category_id === found.category_id ? 1 : 0
      : cat1 && cat2
        ? cat1 === cat2 ? 1 : textSimilarity(cat1, cat2)
        : 0;

  const textScore = textSimilarity(`${lost.title} ${lost.description_public}`, `${found.title} ${found.description_public}`);
  const diffDays = Math.abs(new Date(lost.event_at) - new Date(found.event_at)) / 86400000;
  const dateScore = diffDays <= 0.5 ? 1 : diffDays > 14 ? 0 : Math.max(0, 1 - diffDays / 14);

  const loc1 = (lost.location_name || '').toLowerCase();
  const loc2 = (found.location_name || '').toLowerCase();
  const locationScore =
    lost.location_id && found.location_id
      ? lost.location_id === found.location_id ? 1 : 0.2
      : loc1 && loc2
        ? loc1 === loc2 ? 1 : Math.max(0.2, textSimilarity(loc1, loc2))
        : 0.2;

  let attrScore = 0;
  if (lost.colour && found.colour && lost.colour.trim().toLowerCase() === found.colour.trim().toLowerCase()) attrScore += 0.5;
  if (lost.brand && found.brand && lost.brand.trim().toLowerCase() === found.brand.trim().toLowerCase()) attrScore += 0.5;

  const finalScore = Number(
    ((0.3 * categoryScore + 0.25 * textScore + 0.2 * dateScore + 0.15 * locationScore + 0.1 * attrScore) * 100).toFixed(2)
  );
  const label = finalScore >= 80 ? 'Strong potential match' : finalScore >= 60 ? 'Possible match' : 'Low similarity';
  return { finalScore, label, components: { category: categoryScore, text: textScore, date: dateScore, location: locationScore, attributes: attrScore }, explanation: ['Offline heuristic correlation computed locally.'] };
}

function fileToDataUrl(file) {
  return new Promise((resolve) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => resolve(null);
    reader.readAsDataURL(file);
  });
}

export async function handleOfflineRequest(endpoint, options = {}) {
  const db = loadDb();
  const user = getCurrentUser();
  const method = (options.method || 'GET').toUpperCase();
  const [path, queryString] = endpoint.split('?');
  const params = new URLSearchParams(queryString || '');
  let body = {};
  if (options.body && !(options.body instanceof FormData)) {
    try {
      body = JSON.parse(options.body);
    } catch {
      body = {};
    }
  }

  if (path === '/health') return { status: 'ok', mode: 'offline-local' };
  if (path === '/categories') return { status: 'ok', data: db.categories };
  if (path === '/locations') return { status: 'ok', data: db.campus_locations };
  if (path === '/me') return { status: 'ok', data: user };

  if (path === '/reports' && method === 'GET') {
    let list = [...db.reports];
    const type = params.get('type');
    const category = params.get('category');
    const location = params.get('location');
    const status = params.get('status') || 'open';
    const search = params.get('search');

    if (type && type !== 'all') list = list.filter((r) => r.report_type === type);
    if (category && category !== 'all') {
      const q = category.trim().toLowerCase();
      list = list.filter((r) => r.category_id === category || enrichReport(db, r).categories.name.toLowerCase().includes(q));
    }
    if (location && location !== 'all') {
      const q = location.trim().toLowerCase();
      list = list.filter((r) => r.location_id === location || enrichReport(db, r).campus_locations.name.toLowerCase().includes(q));
    }
    if (status && status !== 'all') list = list.filter((r) => r.status === status);
    if (search) {
      const q = search.trim().toLowerCase();
      list = list.filter((r) => r.title.toLowerCase().includes(q) || (r.description_public || '').toLowerCase().includes(q));
    }
    return { status: 'ok', data: list.map((r) => enrichReport(db, r)) };
  }

  if (path === '/reports' && method === 'POST') {
    const cleanCat = body.categoryName?.trim() || null;
    const cleanLoc = body.locationName?.trim() || null;
    const matchedCat = body.categoryId
      ? db.categories.find((c) => c.id === body.categoryId)
      : cleanCat ? db.categories.find((c) => c.name.toLowerCase() === cleanCat.toLowerCase()) : null;
    const matchedLoc = body.locationId
      ? db.campus_locations.find((l) => l.id === body.locationId)
      : cleanLoc ? db.campus_locations.find((l) => l.name.toLowerCase() === cleanLoc.toLowerCase()) : null;

    const newReport = {
      id: `rep-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      owner_id: user.id,
      report_type: body.reportType || 'lost',
      title: body.title,
      description_public: body.description,
      category_id: matchedCat?.id || body.categoryId || null,
      location_id: matchedLoc?.id || body.locationId || null,
      category_name: cleanCat || matchedCat?.name || null,
      location_name: cleanLoc || matchedLoc?.name || null,
      event_at: body.eventAt || new Date().toISOString(),
      colour: body.colour || null,
      brand: body.brand || null,
      private_notes: body.privateNotes || null,
      status: 'open',
      created_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    };
    db.reports.unshift(newReport);

    const opp = newReport.report_type === 'lost' ? 'found' : 'lost';
    db.reports
      .filter((r) => r.report_type === opp && r.status === 'open')
      .forEach((cand) => {
        const lost = newReport.report_type === 'lost' ? newReport : cand;
        const found = newReport.report_type === 'found' ? newReport : cand;
        const res = compareReports(lost, found);
        if (res.finalScore >= 40) {
          db.matches.push({
            id: `match-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
            lost_report_id: lost.id,
            found_report_id: found.id,
            final_score: res.finalScore,
            explanation: res.explanation,
            status: 'suggested',
            created_at: new Date().toISOString(),
          });
        }
      });

    saveDb(db);
    return { status: 'ok', message: 'Report saved locally (offline mode).', data: { report: enrichReport(db, newReport) } };
  }

  const imgMatch = path.match(/^\/reports\/([^/]+)\/images$/);
  if (imgMatch && method === 'POST') {
    const repId = imgMatch[1];
    const file = options.body instanceof FormData ? options.body.get('image') : null;
    const dataUrl = file ? await fileToDataUrl(file) : null;
    const rep = db.reports.find((r) => r.id === repId);
    if (rep && dataUrl) {
      rep.imageUrl = dataUrl;
      saveDb(db);
    }
    return { status: 'ok', data: { id: `img-${Date.now()}`, report_id: repId, signedUrl: dataUrl } };
  }

  const matchesPath = path.match(/^\/reports\/([^/]+)\/matches$/);
  if (matchesPath && method === 'GET') {
    const id = matchesPath[1];
    const rep = db.reports.find((r) => r.id === id);
    if (!rep) return { status: 'ok', data: [] };
    const isLost = rep.report_type === 'lost';
    const matches = db.matches
      .filter((m) => (isLost ? m.lost_report_id === id : m.found_report_id === id) && m.status !== 'dismissed')
      .map((m) => {
        const target = db.reports.find((r) => r.id === (isLost ? m.found_report_id : m.lost_report_id));
        return { ...m, targetReport: target ? enrichReport(db, target) : null };
      });
    return { status: 'ok', data: matches };
  }

  const closePath = path.match(/^\/reports\/([^/]+)\/close$/);
  if (closePath && method === 'POST') {
    const rep = db.reports.find((r) => r.id === closePath[1]);
    if (rep) {
      rep.status = 'closed';
      saveDb(db);
    }
    return { status: 'ok', data: rep };
  }

  const repIdMatch = path.match(/^\/reports\/([^/]+)$/);
  if (repIdMatch && method === 'GET') {
    const rep = db.reports.find((r) => r.id === repIdMatch[1]);
    if (!rep) throw new Error('Report not found');
    return { status: 'ok', data: enrichReport(db, rep) };
  }

  if (path === '/claims/mine' && method === 'GET') {
    const mine = db.claims
      .filter((c) => c.claimant_id === user.id)
      .map((c) => {
        const rep = db.reports.find((r) => r.id === c.found_report_id);
        return { ...c, foundReport: rep ? enrichReport(db, rep) : null };
      });
    return { status: 'ok', data: mine };
  }

  if (path === '/claims' && method === 'POST') {
    const claim = {
      id: `clm-${Date.now()}`,
      found_report_id: body.foundReportId,
      claimant_id: user.id,
      private_answers: body.privateAnswers || {},
      status: 'pending',
      created_at: new Date().toISOString(),
    };
    db.claims.unshift(claim);
    saveDb(db);
    return { status: 'ok', data: claim };
  }

  if (path === '/claims/moderation/queue') {
    const queue = db.claims.map((c) => {
      const rep = db.reports.find((r) => r.id === c.found_report_id);
      return { ...c, claimant: user, foundReport: rep ? enrichReport(db, rep) : null };
    });
    return { status: 'ok', data: queue };
  }

  if (path === '/notifications') return { status: 'ok', data: db.notifications };
  if (path === '/notifications/read-all') {
    db.notifications.forEach((n) => { n.is_read = true; });
    saveDb(db);
    return { status: 'ok' };
  }

  if (path === '/admin/analytics') {
    const total = db.reports.length;
    const recovered = db.reports.filter((r) => r.status === 'recovered').length;
    return {
      status: 'ok',
      data: {
        metrics: {
          totalReports: total,
          activeLost: db.reports.filter((r) => r.report_type === 'lost' && r.status === 'open').length,
          activeFound: db.reports.filter((r) => r.report_type === 'found' && r.status === 'open').length,
          recoveredCount: recovered,
          pendingClaims: db.claims.filter((c) => c.status === 'pending').length,
          recoveryRate: total > 0 ? Number(((recovered / total) * 100).toFixed(1)) : 0,
          avgRecoveryHours: 12.4,
        },
        categoryDistribution: [],
        locationHotspots: [],
      },
    };
  }

  if (path === '/admin/audit-logs') return { status: 'ok', data: db.audit_logs };

  return { status: 'ok', data: [] };
}
