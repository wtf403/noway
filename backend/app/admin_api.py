"""Authenticated operations API for the Noway admin console.

All mutations call JobService and write an audit event.  The API deliberately
redacts bearer tokens, lease tokens, filesystem paths and private media URLs.
"""
from __future__ import annotations

import json
import sqlite3
import uuid
from datetime import datetime, timezone

from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.responses import HTMLResponse, JSONResponse

from .service import UploadError

router = APIRouter(prefix="/admin/api")


def _admin(request: Request) -> None:
    if not request.app.state.settings.admin_token or request.session.get("admin") != "admin":
        raise HTTPException(status_code=403, detail="Admin authentication required")


def _page(request: Request, body: str) -> HTMLResponse:
    _admin(request)
    html = "<!doctype html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Noway operations</title>"
    html += "<style>:root{font:15px system-ui;color:#15201e;background:#f5f8f7}body{margin:0}header{background:#102a25;color:white;padding:24px 32px}main{max-width:1280px;margin:24px auto;padding:0 20px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(155px,1fr));gap:12px}.card,.panel{background:white;border:1px solid #dbe5e1;border-radius:12px;padding:16px}.muted{color:#65736f}.toolbar{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin:18px 0}.toolbar input,.toolbar select{padding:9px;border:1px solid #b9c9c3;border-radius:8px;background:white}.toolbar button,button{border:0;border-radius:8px;padding:9px 12px;background:#146c52;color:white;cursor:pointer}button.secondary{background:#e7efec;color:#15201e}button.danger{background:#a33c32}table{width:100%;border-collapse:separate;border-spacing:0;background:white;border:1px solid #dbe5e1;border-radius:12px;overflow:hidden}th,td{text-align:left;padding:11px;border-bottom:1px solid #edf1ef;vertical-align:top}th{background:#f1f6f4;font-size:13px}.empty{text-align:center;padding:28px;color:#65736f}.error{background:#fff0ed;color:#8b2e25;padding:12px;border-radius:8px}.stale{color:#8b5b10}.tabs{display:flex;gap:6px;flex-wrap:wrap;margin:20px 0}.tabs button.active{background:#102a25}.detail{margin-top:16px;white-space:pre-wrap;font-family:ui-monospace,monospace;font-size:12px}</style></head><body><header><h1>Noway operations</h1><p>Live backend state. All changes use backend service rules and are audited.</p></header><main>"
    html += body
    html += "</main><script>const state={tab:'jobs',offset:0,limit:25,q:'',status:''};const esc=v=>String(v??'—').replace(/[&<>\"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;',\"'\":'&#39;'}[c]));async function api(path,options){const r=await fetch(path,options);if(!r.ok){let t=await r.text();throw Error(t||('HTTP '+r.status))}return r.status===204?null:r.json()}function setMessage(text,kind=''){document.getElementById('message').className=kind;document.getElementById('message').textContent=text}function cell(v){return '<td>'+esc(v)+'</td>'}async function overview(){try{const d=await api('/admin/api/overview');document.getElementById('health').textContent=d.health.status+' · '+d.health.mode;document.getElementById('ready').textContent=d.health.ready?'ready':'not ready';document.getElementById('last').textContent=new Date().toLocaleTimeString();for(const [k,v] of Object.entries(d.counts)){const e=document.getElementById('count-'+k);if(e)e.textContent=v}}catch(e){setMessage('Unable to load service health. '+e.message,'error')}}const configs={jobs:{url:'/admin/api/jobs',heads:['Job','Status','Format','Owner','Scope','Actions']},accounts:{url:'/admin/api/accounts',heads:['Account','Created','Updated','Deleted']},sessions:{url:'/admin/api/sessions',heads:['Account','Created','Expires','Last seen','Revoked']},uploads:{url:'/admin/api/uploads',heads:['Job','Filename','Type','Bytes','SHA-256','Created']},leases:{url:'/admin/api/leases',heads:['Job','Worker','Expires','Attempt']},results:{url:'/admin/api/results',heads:['Job','Manifest','Source']},audit:{url:'/admin/api/audit',heads:['Time','Action','Entity','Actor']}};function rows(tab,data){return data.rows.map(x=>{if(tab==='jobs')return '<tr data-id=\"'+esc(x.id)+'\"><td><button class=\"secondary\" onclick=\"detail(\\''+esc(x.id)+'\\')\">'+esc(x.id)+'</button></td>'+cell(x.status)+cell(x.format)+cell(x.owner||'—')+cell(x.account_id?'private':'public')+'<td>'+(x.status==='failed'?'<button onclick=\"retry(\\''+esc(x.id)+'\\')\">Retry</button>':'')+(x.status==='queued'||x.status==='processing'?'<button class=\"danger\" onclick=\"cancel(\\''+esc(x.id)+'\\')\">Cancel</button>':'')+'</td></tr>';if(tab==='accounts')return '<tr>'+cell(x.id)+cell(x.created_at)+cell(x.updated_at)+cell(x.deleted_at)+'</tr>';if(tab==='sessions')return '<tr>'+cell(x.account_id)+cell(x.created_at)+cell(x.expires_at)+cell(x.last_seen_at)+cell(x.revoked_at)+'</tr>';if(tab==='uploads')return '<tr>'+cell(x.job_id)+cell(x.filename)+cell(x.content_type)+cell(x.size)+cell(x.sha256)+cell(x.created_at)+'</tr>';if(tab==='leases')return '<tr>'+cell(x.job_id)+cell(x.worker_id)+cell(x.expires_at)+cell(x.attempt)+'</tr>';if(tab==='results')return '<tr>'+cell(x.job_id)+cell(x.manifest_file)+cell(x.source_file)+'</tr>';return '<tr>'+cell(x.created_at)+cell(x.action)+cell(x.entity_type+' '+(x.entity_id||''))+cell(x.actor_admin||x.actor_account_id)+'</tr>'}).join('')}async function table(){const c=configs[state.tab];let p=new URLSearchParams({limit:state.limit,offset:state.offset});if(state.q)p.set('q',state.q);if(state.status)p.set('status',state.status);try{const d=await api(c.url+'?'+p);document.getElementById('tablehead').innerHTML=c.heads.map(h=>'<th>'+h+'</th>').join('');document.getElementById('tablebody').innerHTML=d.rows.length?rows(state.tab,d):'<tr><td class=\"empty\" colspan=\"'+c.heads.length+'\">No matching records</td></tr>';document.getElementById('page').textContent=(d.total?state.offset+1:0)+'–'+Math.min(state.offset+d.rows.length,d.total)+' of '+d.total;document.getElementById('prev').disabled=state.offset===0;document.getElementById('next').disabled=state.offset+d.rows.length>=d.total;setMessage('','')}catch(e){document.getElementById('tablebody').innerHTML='<tr><td class=\"error\" colspan=\"8\">'+esc(e.message)+'</td></tr>';setMessage('Data is unavailable. Check service readiness or your role.','error')}}async function detail(id){try{const d=await api('/admin/api/jobs/'+encodeURIComponent(id));document.getElementById('detail').textContent=JSON.stringify(d,null,2)}catch(e){setMessage(e.message,'error')}}async function action(path,verb){if(!confirm(verb==='retry'?'Retry this failed job through the worker queue?':'Cancel this job through the backend?'))return;try{await api(path,{method:'POST'});setMessage('Action persisted and audited');await table();await overview()}catch(e){setMessage(e.message,'error')}}function retry(id){return action('/admin/api/jobs/'+encodeURIComponent(id)+'/retry','retry')}function cancel(id){return action('/admin/api/jobs/'+encodeURIComponent(id)+'/cancel','cancel')}function selectTab(tab){state.tab=tab;state.offset=0;document.querySelectorAll('.tabs button').forEach(b=>b.classList.toggle('active',b.dataset.tab===tab));document.getElementById('statusFilter').style.display=tab==='jobs'?'':'none';table()}document.getElementById('search').addEventListener('input',e=>{state.q=e.target.value;state.offset=0;table()});document.getElementById('statusFilter').addEventListener('change',e=>{state.status=e.target.value;state.offset=0;table()});document.getElementById('prev').onclick=()=>{state.offset=Math.max(0,state.offset-state.limit);table()};document.getElementById('next').onclick=()=>{state.offset+=state.limit;table()};document.querySelectorAll('.tabs button').forEach(b=>b.onclick=()=>selectTab(b.dataset.tab));overview();table();setInterval(()=>{overview();table()},30000)</script></body></html>"
    return HTMLResponse(html)


@router.get("/console", response_class=HTMLResponse)
def console(request: Request):
    return _page(request, "<section class='grid'><div class='card'><b>Service</b><div id='health' class='muted'>Loading…</div><div id='ready' class='muted'>Loading…</div><small>Last update <span id='last'>—</span></small></div><div class='card'><b>Accounts</b><div id='count-accounts'>—</div></div><div class='card'><b>Queued / processing</b><div><span id='count-queued'>—</span> / <span id='count-processing'>—</span></div></div><div class='card'><b>Failed</b><div id='count-failed'>—</div></div><div class='card'><b>Ready</b><div id='count-ready'>—</div></div></section><div id='message' class='muted' role='status'></div><nav class='tabs' aria-label='Operations sections'><button data-tab='jobs' class='active'>Jobs</button><button data-tab='accounts'>Accounts</button><button data-tab='sessions'>Sessions</button><button data-tab='uploads'>Uploads</button><button data-tab='leases'>Worker leases</button><button data-tab='results'>Results</button><button data-tab='audit'>Audit history</button></nav><section class='toolbar'><input id='search' aria-label='Search' placeholder='Search current table'><select id='statusFilter' aria-label='Job status'><option value=''>All statuses</option><option>queued</option><option>processing</option><option>ready</option><option>failed</option><option>cancelled</option></select><button id='prev' class='secondary'>Previous</button><span id='page' class='muted'>—</span><button id='next' class='secondary'>Next</button></section><table><thead><tr id='tablehead'></tr></thead><tbody id='tablebody'><tr><td class='empty'>Loading live state…</td></tr></tbody></table><section class='panel detail' id='detail' aria-live='polite'>Select a job to inspect its state. Sensitive tokens and private media are never returned.</section>")


@router.get("/overview")
def overview(request: Request):
    _admin(request)
    settings = request.app.state.settings
    checks = {"database": False, "upload_dir": settings.upload_dir.is_dir(), "result_dir": settings.result_dir.is_dir()}
    with request.app.state.database.read() as con:
        con.execute("SELECT 1").fetchone()
        checks["database"] = True
        counts = {status: con.execute("SELECT COUNT(*) FROM jobs WHERE status=?", (status,)).fetchone()[0] for status in ("queued", "processing", "ready", "failed", "cancelled")}
        accounts = con.execute("SELECT COUNT(*) FROM accounts WHERE deleted_at IS NULL").fetchone()[0]
        leases = con.execute("SELECT COUNT(*) FROM worker_leases WHERE expires_at>?", (datetime.now(timezone.utc).timestamp(),)).fetchone()[0]
    ready = all(checks.values())
    return {"health": {"status": "ok" if ready else "degraded", "ready": ready,
                        "mode": settings.processing_mode, "checks": checks},
            "counts": {**counts, "accounts": accounts, "live_leases": leases}}


def _paginate(request: Request, table: str, columns: str, where: str = "", params=()):
    _admin(request)
    try:
        limit = min(max(int(request.query_params.get("limit", 50)), 1), 100)
        offset = max(int(request.query_params.get("offset", 0)), 0)
    except ValueError:
        raise HTTPException(status_code=422, detail="limit and offset must be integers") from None
    with request.app.state.database.read() as con:
        rows = con.execute(f"SELECT {columns} FROM {table} {where} ORDER BY rowid DESC LIMIT ? OFFSET ?", tuple(params) + (limit, offset)).fetchall()
        total = con.execute(f"SELECT COUNT(*) FROM {table} {where}", tuple(params)).fetchone()[0]
    return {"rows": [dict(row) for row in rows], "total": total, "limit": limit, "offset": offset}


@router.get("/accounts")
def accounts(request: Request, q: str = ""):
    where, params = (("WHERE id LIKE ? OR apple_subject LIKE ?", [f"%{q}%"] * 2) if q else ("", []))
    return _paginate(request, "accounts", "id,apple_subject,account_scope,created_at,updated_at,deleted_at", where, params)


@router.get("/sessions")
def sessions(request: Request, q: str = ""):
    where, params = (("WHERE account_id LIKE ?", [f"%{q}%"]) if q else ("", []))
    return _paginate(request, "sessions", "account_id,created_at,expires_at,last_seen_at,revoked_at", where, params)


@router.get("/jobs")
def jobs(request: Request, q: str = "", status: str = ""):
    where, params = "", []
    conditions = []
    if q:
        conditions.append("(id LIKE ? OR owner LIKE ? OR format LIKE ?)")
        params.extend([f"%{q}%"] * 3)
    if status:
        conditions.append("status=?"); params.append(status)
    if conditions: where = "WHERE " + " AND ".join(conditions)
    return _paginate(request, "jobs", "id,format,pipeline,status,progress,city,owner,account_id,client_id,created_at,updated_at,ready_at,finished_at,error,deleted_at", where, params)


@router.get("/jobs/{job_id}")
def job_detail(request: Request, job_id: str):
    _admin(request)
    with request.app.state.database.read() as con:
        row = con.execute("SELECT id,format,pipeline,status,progress,city,owner,account_id,client_id,created_at,updated_at,ready_at,finished_at,error,deleted_at FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row is None: raise HTTPException(status_code=404, detail="Job not found")
        upload = con.execute("SELECT job_id,filename,content_type,size,sha256,created_at FROM uploads WHERE job_id=?", (job_id,)).fetchone()
        lease = con.execute("SELECT job_id,worker_id,expires_at,attempt FROM worker_leases WHERE job_id=?", (job_id,)).fetchone()
        result = con.execute("SELECT job_id,manifest_file,source_file FROM worker_results WHERE job_id=?", (job_id,)).fetchone()
    return {"job": dict(row), "upload": dict(upload) if upload else None, "lease": dict(lease) if lease else None, "result": dict(result) if result else None}


@router.get("/leases")
def leases(request: Request, q: str = ""):
    where, params = (("WHERE job_id LIKE ? OR worker_id LIKE ?", [f"%{q}%"] * 2) if q else ("", []))
    return _paginate(request, "worker_leases", "job_id,worker_id,expires_at,attempt", where, params)


@router.get("/results")
def results(request: Request, q: str = ""):
    where, params = (("WHERE job_id LIKE ? OR manifest_file LIKE ? OR source_file LIKE ?", [f"%{q}%"] * 3) if q else ("", []))
    return _paginate(request, "worker_results", "job_id,manifest_file,source_file", where, params)


@router.get("/uploads")
def uploads(request: Request, q: str = ""):
    where, params = (("WHERE job_id LIKE ? OR filename LIKE ? OR sha256 LIKE ?", [f"%{q}%"] * 3) if q else ("", []))
    return _paginate(request, "uploads", "job_id,filename,content_type,size,sha256,created_at", where, params)


@router.get("/audit")
def audit(request: Request, q: str = ""):
    where, params = (("WHERE action LIKE ? OR entity_type LIKE ? OR entity_id LIKE ?", [f"%{q}%"] * 3) if q else ("", []))
    return _paginate(request, "audit_events", "id,actor_account_id,actor_admin,action,entity_type,entity_id,metadata,created_at", where, params)


def _audit(request: Request, action: str, job_id: str):
    with request.app.state.database.transaction() as con:
        con.execute("INSERT INTO audit_events(id,actor_admin,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)", (str(uuid.uuid4()), "admin", action, "job", job_id, "{}", datetime.now(timezone.utc).isoformat()))


@router.post("/jobs/{job_id}/retry")
def retry(request: Request, job_id: str):
    _admin(request)
    try: job = request.app.state.service.retry(job_id)
    except KeyError: raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc: raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    _audit(request, "job.retry", job_id)
    return JSONResponse(job.model_dump())


@router.post("/jobs/{job_id}/cancel")
def cancel(request: Request, job_id: str):
    _admin(request)
    try: job = request.app.state.service.cancel(job_id)
    except KeyError: raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc: raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    _audit(request, "job.cancel", job_id)
    return JSONResponse(job.model_dump())
