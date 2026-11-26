(() => {
  'use strict';
  const $ = s => document.querySelector(s);
  const slides = [...document.querySelectorAll('.slide')];
  const titles = ['Ship AI features. Know what they cost.','Compare models on the same task','See the choice at scale','Understand customer economics','Find the feature driving spend','Investigate costly cache misses','Let your coding agent investigate','One integration, more room to change','Start with one feature'];
  const notes = [
    '<p><strong>Opening:</strong> AI features create ongoing decisions about quality, cost and speed. DodoRouter provides evidence at the LLM boundary so product and engineering teams can make those decisions together.</p><p>Keep the opening brief. The next slides show concrete examples. Every figure and customer name is illustrative. No customer outcome or savings guarantee is claimed.</p>',
    '<p><strong>Talk track:</strong> use the same captured request set, rubric and judge to compare the incumbent with alternatives. Model B is a candidate for closer review because its example score is close to A at a lower price. The weakest cases matter as much as the average.</p><p>Figures are invented: A score 94, $0.120, 8.4 seconds; B score 92, $0.042, 3.2 seconds; C score 80, $0.016, 1.4 seconds. These are not measurements of named models.</p><p><strong>Available in source:</strong> production-request replay, evaluation rankings, repetitions, rubric feedback, prompt variants and per-request comparisons. Current judge scores use text serialization, not native visual evaluation. A judge score does not prove domain or visual accuracy.</p><p class="source">evaluations.ex · rankings/1, rubric_feedback/1, judge_request/4<br>website/src/docs/dashboard.md · Evaluations</p>',
    '<p><strong>Talk track:</strong> translate a unit-cost difference into a business decision, after the quality review. At 25,000 requests, the illustrative A costs $3,000 and B costs $1,050. The difference is $1,950, or 65%.</p><p>This calculation excludes judge spend, infrastructure, human review and application costs. It is a scenario, not measured savings.</p><p><strong>Available in source:</strong> recording-based projections, apply/revert of benchmark-backed routing changes, and sampled monitoring of live answers. The routing chain is ordered. DodoRouter does not automatically choose a model for each request based on a quality threshold.</p><p class="source">evaluations.ex · savings_projection/3, apply_verdict/3, revert_verdict/2, enable_monitor/3</p>',
    '<p><strong>Talk track:</strong> totals and unit economics answer different questions. Aster has the larger total bill because it completes more operations. Birch costs 2.4 times more per operation, so its workflow is worth investigating.</p><p>Fictional example: Aster $1,200 / 12,000 operations = $0.10. Birch $960 / 4,000 = $0.24. The operation count must come from application instrumentation or a deliberate session convention.</p><p><strong>Status:</strong> end-user attribution was present but uncommitted in the audited workspace. Confirm release status before claiming it is available. X-Dodo-User-Id is an attribution label, not user authentication or a spending limit. This visual is a reporting example, not a native product screenshot.</p><p class="source">logs.ex · spend_by_user/2, session_stats/2<br>In-progress end-user tracking changes</p>',
    '<p><strong>Talk track:</strong> a feature-level breakdown points to the work with the most financial impact. In this invented example, review accounts for $3,000 of $4,800, or 62.5%. Summaries cost $720 and extraction costs $1,080.</p><p><strong>Integration:</strong> separate routers per feature provide a way to attribute traffic and spend. The application still supplies its feature/operation mapping. This is a proposed reporting composition, not a claim of a native feature-tag dashboard.</p><p class="source">routers.ex; logs.ex<br>website/src/docs/concepts.md · Routers and Sessions</p>',
    '<p><strong>Talk track:</strong> volatile content near the beginning can make repeated context miss the cache. DodoRouter records changes in request structure and provider-reported cache usage. The team forms a hypothesis, changes the prompt and validates the result.</p><p>Ten requests each contain 60,000 repeated tokens and 2,000 new tokens. No reuse: 620,000 × $3/million = $1.86. Assumed reuse: 80,000 × $3/million + 540,000 × $0.30/million = $0.402, displayed as $0.40.</p><p>Rates are hypothetical. The scenario excludes output, cache-write premiums and expiry effects, and assumes eligible reuse. Both scenarios process 620,000 input tokens. Changed structure can explain a miss but does not prove the provider’s cause. DodoRouter does not automatically rearrange the prompt.</p><p class="source">logs/cache_diagnostics.ex · diagnose/2<br>logs/token_attribution.ex · attribute/5</p>',
    '<p><strong>Talk track:</strong> a developer can ask a coding agent a question and let it follow scoped evidence through DodoRouter, rather than manually correlating logs.</p><p>Example MCP sequence: get_guide, get_session, list_logs, get_log. A request-body inspection can identify the timestamp after structural cache evidence points to the system content. The displayed finding is scripted, not a live agent result.</p><p><strong>Available in source:</strong> OAuth-authenticated MCP analytics, replay/evaluation tools, separate permission for request bodies and audit logging including denials. Benchmarks incur provider spend. The user chooses the judge and approves intended production changes.</p><p class="source">mcp/tools.ex; priv/agent/evals_guide.md<br>website/src/docs/agent-access.md</p>',
    '<p><strong>Talk track:</strong> keep the product’s experience and business logic in the application. DodoRouter provides a reusable boundary for model access, observation, evaluation and failure handling.</p><p>Endpoints include OpenAI-compatible Chat Completions and Responses, plus Anthropic-compatible Messages. Configured routing steps have provider keys and ordered fallbacks for eligible failures. Compatibility must still be checked for model capabilities and format-specific fields.</p><p><strong>Not claimed:</strong> tenant budget enforcement, end-customer billing, application authorization, automatic learning, tool execution or prompt-injection protection. Those remain application responsibilities.</p><p class="source">proxy/fallback_chain.ex; website/src/docs/concepts.md</p>',
    '<p><strong>Closing:</strong> propose a bounded pilot on one feature. Capture representative traffic, include difficult cases and retain the current model as a baseline. Compare a small set of models and one prompt hypothesis against agreed criteria.</p><p>The decision might be to keep the current model. A useful outcome is an evidence-backed decision, not a promised saving. If a change holds up, apply it deliberately and monitor live quality.</p><p><strong>Deck status:</strong> illustrative visuals, not production screenshots. Source capabilities were audited locally. Deployment status was not verified. Customer attribution and MCP router management were in-progress changes at that audit.</p>'
  ];
  let current = 0;
  function fit() {
    const controlHeight = window.innerWidth <= 600 ? 54 : 66;
    const scale = Math.min(Math.max(1,window.innerWidth-24)/1600, Math.max(1,window.innerHeight-controlHeight-24)/900);
    $('#stage').style.transform = `scale(${scale})`;
    $('#stage').dataset.scale = String(scale);
  }
  function show(n, updateHash=true) {
    current=Math.max(0,Math.min(slides.length-1,n));
    slides.forEach((s,i)=>{s.hidden=i!==current;s.classList.toggle('active',i===current)});
    $('#page-count').textContent=`${current+1} / ${slides.length}`;
    $('#previous').disabled=current===0;$('#next').disabled=current===slides.length-1;
    document.querySelectorAll('[data-slide]').forEach(b=>b.setAttribute('aria-current',String(Number(b.dataset.slide)===current)));
    $('#notes-content').innerHTML=`<h3>${titles[current]}</h3>${notes[current]}`;
    document.title=`${current+1}. ${titles[current]} — DodoRouter`;
    if(updateHash){try{history.replaceState(null,'',`#${slides[current].id}`)}catch{}}
  }
  $('#overview-grid').innerHTML=titles.map((title,i)=>`<button data-slide="${i}"><small>${String(i+1).padStart(2,'0')}</small><span>${title}</span></button>`).join('');
  document.querySelectorAll('[data-slide]').forEach(b=>b.onclick=()=>{show(Number(b.dataset.slide));$('#overview-dialog').close()});
  $('#previous').onclick=()=>show(current-1);$('#next').onclick=()=>show(current+1);
  $('#notes-button').onclick=()=>$('#notes-dialog').showModal();
  $('#overview-button').onclick=()=>$('#overview-dialog').showModal();
  document.querySelectorAll('[data-close]').forEach(b=>b.onclick=()=>document.getElementById(b.dataset.close).close());
  $('#fullscreen').onclick=async()=>{try{if(document.fullscreenElement)await document.exitFullscreen();else await document.documentElement.requestFullscreen()}catch{$('#fullscreen').textContent='Use browser fullscreen'}};
  document.addEventListener('fullscreenchange',()=>{$('#fullscreen').textContent=document.fullscreenElement?'Exit fullscreen':'Fullscreen';fit()});
  document.addEventListener('keydown',e=>{
    if(e.ctrlKey||e.metaKey||e.altKey||document.querySelector('dialog[open]'))return;
    if(e.key==='ArrowRight'||e.key==='PageDown'||(e.key===' '&&e.target.tagName!=='BUTTON')){e.preventDefault();show(current+1)}
    else if(e.key==='ArrowLeft'||e.key==='PageUp'){e.preventDefault();show(current-1)}
    else if(e.key==='Home'){e.preventDefault();show(0)}
    else if(e.key==='End'){e.preventDefault();show(slides.length-1)}
    else if(e.key.toLowerCase()==='n')$('#notes-dialog').showModal();
    else if(e.key.toLowerCase()==='o')$('#overview-dialog').showModal();
    else if(e.key.toLowerCase()==='f')$('#fullscreen').click();
  });
  let touch=null;
  $('#viewport').addEventListener('touchstart',e=>{if(e.touches.length===1)touch={x:e.touches[0].clientX,y:e.touches[0].clientY}},{passive:true});
  $('#viewport').addEventListener('touchend',e=>{if(!touch||!e.changedTouches.length)return;const dx=e.changedTouches[0].clientX-touch.x,dy=e.changedTouches[0].clientY-touch.y;if(Math.abs(dx)>65&&Math.abs(dx)>Math.abs(dy)*1.5)show(current+(dx<0?1:-1));touch=null},{passive:true});
  window.addEventListener('resize',fit);
  window.addEventListener('hashchange',()=>{const i=slides.findIndex(s=>`#${s.id}`===location.hash);if(i>=0)show(i,false)});
  const initial=slides.findIndex(s=>`#${s.id}`===location.hash);fit();show(initial<0?0:initial,false);
})();
