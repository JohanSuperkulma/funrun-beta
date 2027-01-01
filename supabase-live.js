const { createClient } = await import("https://esm.sh/@supabase/supabase-js@2")
  .catch(() => import("https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm"));
import { supabaseConfig } from "./supabase-config.js";

const $ = selector => document.querySelector(selector);
const authGate = $("#auth-gate");
const appView = $("#app-view");
const statusNode = $("#status");
const setStatus = message => { statusNode.textContent = message || ""; };
const configured = supabaseConfig.url && supabaseConfig.publishableKey && !supabaseConfig.publishableKey.includes("PASTE_");
const PACKAGE_RADIUS_METERS = 5;
const DEFAULT_OPTIONS = {
  zone: [], pendingPackages: [],
  positionDisplay: "names", positionPrecision: "approx", outsideRule: "out", packagesEnabled: false
};

if (!configured) {
  authGate.hidden = false;
  $("#setup-note").hidden = false;
  $("#auth-form").hidden = true;
} else {
  const authErrorParams = new URLSearchParams(location.hash.slice(1));
  const queryAuthErrors = new URLSearchParams(location.search);
  const redirectError = authErrorParams.get("error_description") || queryAuthErrors.get("error_description");
  if (redirectError) {
    setStatus("Innloggingslenken kunne ikke brukes. Be om en ny lenke.");
    const clean = new URL(location.href);
    ["error","error_code","error_description"].forEach(key => clean.searchParams.delete(key));
    clean.hash = "";
    history.replaceState(null, "", clean);
  }
  const supabase = createClient(supabaseConfig.url, supabaseConfig.publishableKey, {
    auth: { flowType: "implicit", detectSessionInUrl: true, persistSession: true, autoRefreshToken: true }
  });
  const resumeKey = id => "funrun-active-room:" + id;
  const rememberRoom = id => { try { if(user?.id && id) localStorage.setItem(resumeKey(user.id),id); } catch(_) {} };
  const forgetRoom = () => { try { if(user?.id) localStorage.removeItem(resumeKey(user.id)); } catch(_) {} };
  const rememberedRoom = () => { try { return user?.id ? localStorage.getItem(resumeKey(user.id)) : null; } catch(_) { return null; } };
  let restoringRoom = false;
  let user = null, roomId = null, room = null, members = [], roles = [], requests = [], packages = [];
  let pendingPhone = "", pendingPhoneName = "";
  let channel = null, refreshTimer = null, refreshBusy = false, refreshAgain = false, gameTimer = null;
  let gpsWatch = null, gameMap = null, setupMap = null, ownMarker = null, setupLayers = null, gameLayers = null;
  let gpsAttemptedRoom = null, gpsRetry = null;
  let otherMarkers = new Map(), gameOptions = { ...DEFAULT_OPTIONS }, mapTool = null, searchResults = [];
  let lastSetupZoneKey = "", lastGameZoneKey = "";
  let settingsDirty = false, lastPositionSentAt = 0, lastPositionFetchAt = 0, positionFetchBusy = false;
  let shopState = null, shopBusy = false, shopFetchAt = 0, shopPanel = null;
  let currentPosition = null, lastDistancePoint = null, distanceMeters = 0, gpsWarnings = 0;
  let outsideTimer = null, outside = false, packageClaimBusy = new Set(), lastAdvanceAt = 0;

  const currentRole = () => roles.find(row => row.user_id === user?.id)?.role || null;
  const currentName = () => String(user?.user_metadata?.display_name || user?.email?.split("@")[0] || "Spiller").slice(0, 24);
  const requestedName = () => ($("#display-name").value.trim() || currentName()).slice(0, 24);
  const normalizePhoneNumber = value => {
    let phone=value.trim().replace(/[\s().-]/g,"");
    if(phone.startsWith("00"))phone="+"+phone.slice(2);
    if(/^\d{8}$/.test(phone))phone="+47"+phone;
    if(!/^\+[1-9]\d{7,14}$/.test(phone))throw new Error("Skriv inn et gyldig telefonnummer med landskode, for eksempel +47 123 45 678.");
    return phone;
  };
  const isHost = () => room?.host_id === user?.id;
  const setView = name => {
    $("#home-view").hidden = name !== "home";
    $("#room-view").hidden = name !== "room";
    $("#game-view").hidden = name !== "game";
  };
  const showError = (error, fallback = "Noe gikk galt. Prøv igjen.") => {
    const message = String(error?.message || "");
    if (/game_options|funrun_save_full_setup|funrun_packages|funrun_get_area_status|funrun_get_visible_positions|funrun_apply_zone_penalty|funrun_claim_package/i.test(message)) {
      $("#setup-note").hidden = false;
      setStatus("FunRun-databasen må oppdateres før alle funksjonene kan brukes.");
      return;
    }
    setStatus(message || fallback);
  };
  const callRpc = async (name, args) => {
    const { data, error } = await supabase.rpc(name, args);
    if (error) throw error;
    return data;
  };
  const mapTiles = target => window.L.tileLayer("https://tile.openstreetmap.org/{z}/{x}/{y}.png", {
    maxZoom: 19, attribution: '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors'
  }).addTo(target);
  const clearRemoteMarkers = () => {
    otherMarkers.forEach(marker => marker.remove());
    otherMarkers.clear();
  };
  const closeMaps = () => {
    clearPackageHunters();
    clearRemoteMarkers();
    if (ownMarker) ownMarker.remove();
    ownMarker = null;
    if (gameMap) gameMap.remove();
    if (setupMap) setupMap.remove();
    gameMap = null; setupMap = null; gameLayers = null; setupLayers = null;
  };
  const stopGps = (message = true) => {
    if (gpsWatch !== null && navigator.geolocation) navigator.geolocation.clearWatch(gpsWatch);
    gpsWatch = null;
    if (outsideTimer) clearTimeout(outsideTimer);
    outsideTimer = null; outside = false;
    $("#gps-toggle").textContent = "Start GPS";
    if (roomId && user) callRpc("funrun_delete_position", { p_room_id: roomId }).catch(() => {});
    if (ownMarker) { ownMarker.remove(); ownMarker = null; }
    currentPosition = null;
    lastDistancePoint = null;
    if (message && room?.phase === "live") $("#gps-status").textContent = "GPS er stoppet. Posisjonen er fjernet fra runden.";
  };
  const unsubscribeRoom = () => {
    if (channel) supabase.removeChannel(channel).catch(() => {});
    channel = null;
    if (refreshTimer) clearTimeout(refreshTimer);
    refreshTimer = null;
    if (gameTimer) clearInterval(gameTimer);
    gameTimer = null;
    if (gpsRetry) clearTimeout(gpsRetry);
    gpsRetry = null; gpsAttemptedRoom = null;
    if (gpsWatch !== null && navigator.geolocation) navigator.geolocation.clearWatch(gpsWatch);
    gpsWatch = null;
    if (outsideTimer) clearTimeout(outsideTimer);
    outsideTimer = null;
    closeMaps();
    roomId = null; room = null; members = []; roles = []; requests = []; packages = [];
    lastSetupZoneKey = ""; lastGameZoneKey = "";
    shopState=null;shopFetchAt=0;teamChoices=[];teamRenderKey="";teamPollAt=0;teamEntered=null;closeShop();
    settingsDirty = false; currentPosition = null; lastDistancePoint = null; distanceMeters = 0; gpsWarnings = 0;
    hideResults();setView("home");
  };
  const ensureSetupMap = () => {
    if (setupMap || !window.L) return;
    setupMap = window.L.map("setup-map", { zoomControl: true }).setView([59.197, 9.608], 14);
    mapTiles(setupMap);
    setupLayers = window.L.layerGroup().addTo(setupMap);
    setupMap.on("click", event => {
      if (!isHost() || room?.phase !== "lobby" || !mapTool) return;
      const point = { lat: event.latlng.lat, lng: event.latlng.lng };
      if (mapTool === "zone") {
        if (gameOptions.zone.length >= 24) { setStatus("Et område kan ha maks 24 punkter."); return; }
        gameOptions.zone.push(point);
      } else if (mapTool === "shop") {
        if (!$("#shop-enabled").checked) { setStatus("Slå på shop først."); return; }
        if ((gameOptions.shops||[]).length >= 4) { setStatus("Du kan plassere maks 4 shopper."); return; }
        if (gameOptions.zone.length < 3 || !insideZone(point,gameOptions.zone)) { setStatus("Plasser shoppen inne i spilleområdet."); return; }
        (gameOptions.shops ||= []).push(point);
      } else if (mapTool === "package") {
        if (!gameOptions.packagesEnabled) { setStatus("Slå på pakker i rundeoppsettet først."); return; }
        if (gameOptions.pendingPackages.length >= 8) { setStatus("Du kan legge ut maks 8 pakker."); return; }
        if (gameOptions.zone.length >= 3 && !insideZone(point, gameOptions.zone)) { setStatus("Plasser pakken innenfor spilleområdet."); return; }
        gameOptions.pendingPackages.push(point);
      }
      settingsDirty = true;
      renderSetupMap();
      renderMapSummary();
    });
    window.requestAnimationFrame(() => setupMap && setupMap.invalidateSize());
  };
  const ensureGameMap = () => {
    if (gameMap || !window.L) return;
    gameMap = window.L.map("game-map", { zoomControl: false }).setView([59.197, 9.608], 15);
    mapTiles(gameMap);
    gameLayers = window.L.layerGroup().addTo(gameMap);
    window.requestAnimationFrame(() => gameMap && gameMap.invalidateSize());
  };
  const renderSetupMap = () => {
    ensureSetupMap();
    if (!setupMap || !setupLayers) return;
    setupLayers.clearLayers();
    if (gameOptions.zone.length >= 2) window.L.polyline(gameOptions.zone.map(p => [p.lat,p.lng]), { color:"#36a56c", weight:4, dashArray:"7 6" }).addTo(setupLayers);
    if (gameOptions.zone.length >= 3) window.L.polygon(gameOptions.zone.map(p => [p.lat,p.lng]), { color:"#36a56c", weight:3, fillColor:"#36a56c", fillOpacity:.08 }).addTo(setupLayers);
    gameOptions.zone.forEach((p,i) => window.L.circleMarker([p.lat,p.lng], { radius:5, color:"#fff", weight:2, fillColor:"#36a56c", fillOpacity:1 }).bindTooltip(String(i+1)).addTo(setupLayers));
    if(gameOptions.shopEnabled) (gameOptions.shops||[]).forEach(p=>drawShop(p,setupLayers));
    const pending = gameOptions.pendingPackages || packages.filter(p => !p.claimed_at).map(p => ({lat:p.lat,lng:p.lng}));
    pending.forEach(p => {
      window.L.circle([p.lat,p.lng], { radius:PACKAGE_RADIUS_METERS, color:"#f2c94c", weight:3, fillColor:"#f2c94c", fillOpacity:.18 }).addTo(setupLayers);
      window.L.marker([p.lat,p.lng], { icon:window.L.divIcon({ className:"", html:"<span style='font-size:24px'>📦</span>", iconSize:[28,28], iconAnchor:[14,14] }) }).addTo(setupLayers);
    });
    const zoneKey = JSON.stringify(gameOptions.zone);
    if (gameOptions.zone.length && zoneKey !== lastSetupZoneKey && mapTool !== "zone") {
      const bounds = window.L.latLngBounds(gameOptions.zone.map(p => [p.lat,p.lng]));
      if (bounds.isValid()) setupMap.fitBounds(bounds.pad(.16), { animate:false });
      lastSetupZoneKey = zoneKey;
    }
    window.requestAnimationFrame(() => setupMap && setupMap.invalidateSize());
  };
  const renderMapSummary = () => {
    const count = gameOptions.zone.length;
    const packageText = gameOptions.packagesEnabled ? " · " + (gameOptions.pendingPackages || packages.filter(p => !p.claimed_at).map(p=>({lat:p.lat,lng:p.lng}))).length + " pakker" : "";
    $("#map-summary").textContent = (count >= 3 ? count + " punkter i spilleområdet" : count + "/3 områdepunkter") + packageText;
  };
  const setMapTool = tool => {
    mapTool = mapTool === tool ? null : tool;
    document.querySelectorAll("[data-map-tool]").forEach(button => button.classList.toggle("selected", button.dataset.mapTool === mapTool));
    const help = mapTool === "zone" ? "Trykk på kartet for å tegne spilleområdet. Minst tre punkter." :
      mapTool === "shop" ? "Trykk inne i sonen for å plassere en shop. Maks 4." :
      mapTool === "package" ? "Trykk på kartet for å plassere pakker. Maks 8. Hver pakke får en gul sirkel på 5 meter." :
      "Kartredigeringen er ferdig. Trykk på et verktøy for å tegne eller plassere markører.";
    $("#map-instructions").textContent = help;
  };
  const hydrateSettings = () => {
    if (!room || settingsDirty) return;
    const options = { ...DEFAULT_OPTIONS, ...(room.game_options || {}) };
    options.zone = Array.isArray(options.zone) ? options.zone : [];
    options.pendingPackages = packages.filter(p => !p.claimed_at).map(p => ({lat:p.lat,lng:p.lng}));
    gameOptions = options;
    $("#mode").value = room.mode || "tag";
    $("#team-mode").value=options.teamMode||"random";
    $("#hunter-count").value=options.hunterCount||1;
    $("#hunter-count-wrap").hidden=$("#team-mode").value!=="random";
    $("#minutes").value = room.duration_minutes || 30;
    $("#headstart-enabled").checked = Number(room.headstart_seconds || 0) > 0;
    $("#headstart-seconds").value = Number(room.headstart_seconds || 60);
    $("#headstart-wrap").hidden = !$("#headstart-enabled").checked;
    const reveal = Number(room.reveal_every_minutes || 0);
    const preset = ["0","1","5","10","15","20","25","30","40","50","60"].includes(String(reveal));
    $("#reveal-every").value = preset ? String(reveal) : "custom";
    $("#custom-interval").value = preset ? 7 : reveal;
    $("#custom-interval-wrap").hidden = preset;
    $("#reveal-seconds").value = room.reveal_seconds || 15;
    $("#position-display").value = options.positionDisplay || "names";
    $("#position-precision").value = options.positionPrecision || "approx";
    $("#outside-rule").value = options.outsideRule || "out";
    $("#packages-enabled").checked = Boolean(options.packagesEnabled);
    $("#shop-enabled").checked = Boolean(options.shopEnabled);
    renderMapSummary();
  };
  let teamChoices=[],teamRefreshBusy=false,teamPollAt=0,teamRenderKey="",teamEntered=null,teamActionBusy=false;
  const renderTeams=()=>{
    const panel=$("#team-lobby");panel.hidden=room?.phase!=="lobby";if(panel.hidden||!user)return;
    const mine=teamChoices.find(c=>c.user_id===user.id)?.role;
    const key=JSON.stringify([members.map(m=>[m.user_id,m.display_name]),teamChoices,isHost(),user.id]);
    $("#team-random-controls").hidden=!isHost();
    if(key===teamRenderKey)return;teamRenderKey=key;
    for(const role of ["hunter","runner"]){
      const list=$("#"+role+"-list"),group=members.filter(m=>teamChoices.some(c=>c.user_id===m.user_id&&c.role===role));
      $("#"+role+"-total").textContent=group.length;list.replaceChildren();
      if(!group.length){const empty=document.createElement("p");empty.className="note";empty.textContent="Ingen spillere";list.append(empty);}
      for(const m of group){
        const row=document.createElement("div");row.className="team-member";row.textContent=m.display_name+(m.user_id===user.id?" · deg":"")+(m.user_id===room.host_id?" · vert":"");
        if(isHost()&&m.user_id!==user.id){const move=document.createElement("button");move.type="button";move.textContent="Flytt";move.style.cssText="display:block;width:100%;margin-top:5px;padding:4px";move.onclick=()=>chooseTeam(m.user_id,role==="hunter"?"runner":"hunter");row.append(move);}
        list.append(row);
      }
      const button=$(role==="hunter"?"#join-hunters":"#join-runners");button.textContent=mine===role?"✓ Ditt lag":"Bli med";button.disabled=mine===role;button.classList.toggle("primary",mine===role);
    }
    const valid=teamChoices.length===members.length&&teamChoices.some(c=>c.role==="hunter")&&teamChoices.some(c=>c.role==="runner");
    $("#team-status").textContent=valid?"Begge lag har spillere.":"Velg minst én jeger og én som gjemmer seg.";
    $("#team-help").textContent="Velg laget ditt med knappen under laget.";
    if(!teamActionBusy)$("#start-round").disabled=!isHost()||members.length<2||!(gameOptions.zone?.length>=3)||!valid;
  };
  const fetchTeams=async(force=false)=>{
    if(!roomId||room?.phase!=="lobby"||teamRefreshBusy||(!force&&Date.now()-teamPollAt<3000))return;
    const id=roomId;teamRefreshBusy=true;teamPollAt=Date.now();
    try{
      if(teamEntered!==id){await callRpc("funrun_enter_team_lobby",{p_room_id:id});teamEntered=id;}
      const data=await callRpc("funrun_team_choices",{p_room_id:id});if(roomId===id){teamChoices=data||[];renderTeams();}
    }catch(e){if(roomId===id)$("#team-status").textContent=e.message||"Kunne ikke hente lagene.";}
    finally{teamRefreshBusy=false;}
  };
  const chooseTeam=async(id,role)=>{
    if(!roomId||teamActionBusy)return;teamActionBusy=true;
    try{await callRpc("funrun_choose_team",{p_room_id:roomId,p_user_id:id,p_role:role});teamRenderKey="";await fetchTeams(true);}
    catch(e){$("#team-status").textContent=e.message||"Kunne ikke velge lag.";}
    finally{teamActionBusy=false;renderTeams();}
  };
  $("#join-hunters").onclick=()=>chooseTeam(user.id,"hunter");
  $("#join-runners").onclick=()=>chooseTeam(user.id,"runner");
  $("#team-random").onclick=async()=>{
    if(!roomId||!isHost()||teamActionBusy)return;
    const count=Number($("#shuffle-count").value);
    if(!Number.isInteger(count)||count<1||count>=members.length){$("#team-status").textContent="Velg minst én jeger og én som gjemmer seg.";return;}
    teamActionBusy=true;$("#team-random").disabled=true;
    try{await callRpc("funrun_shuffle_teams",{p_room_id:roomId,p_count:count});teamRenderKey="";await fetchTeams(true);}
    catch(e){$("#team-status").textContent=e.message||"Kunne ikke trekke lag.";}
    finally{teamActionBusy=false;$("#team-random").disabled=false;renderTeams();}
  };
  const renderPlayers = () => {
    $("#player-list").replaceChildren(...members.map(member => {
      const li = document.createElement("li");
      const label = document.createElement("span"); label.textContent = member.display_name + (member.user_id === room.host_id ? " · vert" : "");
      li.append(label); return li;
    }));
    $("#start-round").textContent = members.length < 2 ? "Venter på minst én spiller til" : "Start runden";
  };

  let resultsRoomId = null, resultsLoading = false;
  const resultsPanel = () => {
    let panel = $("#round-results");
    if (panel) return panel;
    panel = document.createElement("section");
    panel.id = "round-results";
    panel.hidden = true;
    panel.setAttribute("aria-label","Resultater fra runden");
    panel.innerHTML = '<div class="results-inner"><p class="results-kicker">FUNRUN · RUNDE FERDIG</p><h1 id="results-winner">Resultater</h1><div class="results-personal"><h2>Din statistikk</h2><div id="results-own"></div></div><h2>Poengtavle</h2><ol id="results-board"></ol><p class="results-note">Poeng: 100 per tatt spiller eller kontrollpunkt, 25 per pakke. Ved likt poeng er lengst distanse først.</p><p id="results-status" role="status"></p><button class="primary" id="results-lobby" type="button">Til lobby</button></div>';
    const style = document.createElement("style");
    style.textContent = `
      #round-results[hidden]{display:none!important}
      #round-results{position:fixed;inset:0;z-index:2000;overflow:auto;background:#14221b;color:#f4f7f3;padding:calc(22px + env(safe-area-inset-top)) 18px calc(24px + env(safe-area-inset-bottom));font-family:system-ui,sans-serif}
      body.results-active #game-view{display:none!important}
      .results-inner{max-width:620px;margin:auto}
      .results-kicker{color:#8ce5ad;font-weight:800;letter-spacing:.12em;font-size:12px}
      #results-winner{font-size:clamp(30px,8vw,48px);margin:8px 0 22px}
      .results-personal,.results-row{background:#203128;border:1px solid #405448;border-radius:16px;padding:16px}
      .results-personal h2{margin:0 0 10px;font-size:20px}
      #results-own{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
      .results-stat{background:#17251c;border-radius:10px;padding:10px;font-size:13px;color:#c8d7cd}
      .results-stat strong{display:block;font-size:23px;color:#8ce5ad}
      #results-board{list-style:none;padding:0;display:grid;gap:8px}
      .results-row{display:flex;align-items:center;gap:12px;padding:12px}
      .results-row .rank{color:#8ce5ad;font-size:20px;font-weight:800;min-width:32px}
      .results-row .name{flex:1;overflow-wrap:anywhere}
      .results-row .score{font-weight:800;color:#8ce5ad}
      .results-row small{display:block;color:#bdcfc2;font-size:12px}
      .results-note,#results-status{color:#bdcfc2;font-size:13px}
      #results-lobby{width:100%;padding:14px;margin-top:8px}
    `;
    document.head.append(style); document.body.append(panel);
    panel.querySelector("#results-lobby").addEventListener("click",async()=>{
      if(!isHost()){panel.querySelector("#results-status").textContent="Vent til verten går tilbake til lobbyen.";return;}
      const button=panel.querySelector("#results-lobby");button.disabled=true;
      try{await callRpc("funrun_return_to_lobby",{p_room_id:roomId});await refreshRoom();}
      catch(error){panel.querySelector("#results-status").textContent=error.message||"Kunne ikke åpne lobbyen.";}
      finally{button.disabled=false;}
    });
    return panel;
  };
  const hideResults = () => {
    const panel=$("#round-results");if(panel)panel.hidden=true;
    document.body.classList.remove("results-active");resultsRoomId=null;
  };
  const showResults = async () => {
    const panel=resultsPanel();panel.hidden=false;document.body.classList.add("results-active");
    panel.querySelector("#results-winner").textContent=room.winner==="hunter"?"Jegerlaget vant!":room.winner==="runners"?"Flukterne vant!":"Runden er ferdig!";
    panel.querySelector("#results-lobby").textContent=isHost()?"Til lobby":"Vent på verten";
    panel.querySelector("#results-lobby").disabled=!isHost();
    if(resultsRoomId===roomId||resultsLoading)return;
    resultsLoading=true;const id=roomId;
    panel.querySelector("#results-status").textContent="Henter resultater …";
    try{
      const rows=await callRpc("funrun_round_results",{p_room_id:id});
      if(roomId!==id||room?.phase!=="finished")return;
      const own=rows.find(row=>row.user_id===user.id);
      const ownBox=panel.querySelector("#results-own");ownBox.replaceChildren();
      const stats=[["Poeng",own?.points||0],["Distanse",(Number(own?.meters||0)/1000).toFixed(2)+" km"],["Tok andre",own?.tags||0],["Ble tatt",own?.caught||0],["Pakker",own?.packages||0],["Kontrollpunkter",own?.checkpoints||0]];
      for(const [label,value] of stats){const item=document.createElement("div");item.className="results-stat";const strong=document.createElement("strong");strong.textContent=String(value);item.append(strong,document.createTextNode(label));ownBox.append(item);}
      const board=panel.querySelector("#results-board");board.replaceChildren();
      rows.forEach((row,index)=>{const li=document.createElement("li");li.className="results-row";const rank=document.createElement("span");rank.className="rank";rank.textContent=String(index+1)+".";
        const name=document.createElement("span");name.className="name";name.textContent=row.display_name+(row.user_id===user.id?" (deg)":"");const detail=document.createElement("small");detail.textContent=(Number(row.meters)/1000).toFixed(2)+" km";name.append(detail);
        const score=document.createElement("span");score.className="score";score.textContent=row.points+" p";li.append(rank,name,score);board.append(li);});
      resultsRoomId=id;panel.querySelector("#results-status").textContent=isHost()?"":"Verten kan åpne lobbyen for neste runde.";
    }catch(error){panel.querySelector("#results-status").textContent="Resultatene kunne ikke hentes. Databasen må ha supabase-results.sql. "+(error.message||"");}
    finally{resultsLoading=false;}
  };

  const renderRoom = () => {
    if(room?.phase!=="finished")hideResults();
    if (!roomId || !room) return;
    $("#room-code").textContent = room.code;
    renderPlayers();
    renderTeams();fetchTeams();
    $("#host-controls").hidden = !isHost() || room.phase !== "lobby";
    $("#leave-room").hidden = room.phase === "live";
    if (room.phase === "live" || room.phase === "finished") setView("game");
    else setView("room");
    if (room.phase === "lobby") { hydrateSettings(); ensureSetupMap(); renderSetupMap(); }
    const hasZone = gameOptions.zone?.length >= 3;
    $("#start-round").disabled = !isHost() || members.length < 2 || !hasZone || !teamChoices.some(c=>c.role==="hunter") || !teamChoices.some(c=>c.role==="runner") || teamChoices.length!==members.length;
  };
  const positionOptions = () => room?.game_options || DEFAULT_OPTIONS;
  const packageHunterMarkers=new Map();
  const clearPackageHunters=()=>{packageHunterMarkers.forEach(m=>m.remove());packageHunterMarkers.clear();};
  const syncPackageHunters=async()=>{
    if(currentRole()!=="runner"||!gameMap){clearPackageHunters();return;}
    if(!shopState?.locks?.includes("hunter_view") && !(shopState?.packageEffects||[]).includes("hunter_view")){clearPackageHunters();return;}
    try{
      const {data,error}=await supabase.rpc("funrun_package_hunter_view",{p_room_id:roomId});if(error)throw error;
      const active=new Set();
      for(const p of data||[]){active.add(p.user_id);let m=packageHunterMarkers.get(p.user_id);
        if(!m){m=window.L.circleMarker([p.lat,p.lng],{radius:10,color:"#fff",weight:3,fillColor:"#ef5555",fillOpacity:1}).bindTooltip("Jeger",{permanent:true,direction:"top"}).addTo(gameMap);packageHunterMarkers.set(p.user_id,m);}
        else m.setLatLng([p.lat,p.lng]);
      }
      packageHunterMarkers.forEach((m,id)=>{if(!active.has(id)){m.remove();packageHunterMarkers.delete(id);}});
    }catch(_){clearPackageHunters();}
  };
  const addMarkerForPosition = (point, display) => {
    let lat = Number(point.lat), lng = Number(point.lng);
    const options = positionOptions();
    // The server applies the permitted position precision.
    const name = members.find(member => member.user_id === point.user_id)?.display_name || "Spiller";
    let marker = otherMarkers.get(point.user_id);
    if (!marker) { if (!gameMap) return; marker = window.L.circleMarker([lat,lng], { radius:10, color:"#fff", weight:2, fillColor:"#47c879", fillOpacity:.95 }).addTo(gameMap); otherMarkers.set(point.user_id, marker); }
    marker.setLatLng([lat,lng]);
    if (display === "names" || members.some(m=>m.user_id===point.user_id)) marker.bindTooltip(name, { permanent:true, direction:"top" }); else marker.unbindTooltip();
  };
  const syncPositions = async () => {
    const options = positionOptions();
    const revealing = room?.phase === "live" && room.started_at && Date.parse(room.started_at) <= Date.now() && currentRole() === "hunter";
    const areaStatus = $("#area-status");
    if (!revealing || !roomId) { areaStatus.hidden = true; clearRemoteMarkers(); return; }
    areaStatus.hidden = true;
    if (positionFetchBusy || Date.now() - lastPositionFetchAt < 3500) return;
    positionFetchBusy = true; lastPositionFetchAt = Date.now();
    try { const { data, error } = await supabase.rpc("funrun_get_visible_positions", { p_room_id: roomId }); if (error) throw error; const active = new Set(); for (const point of data || []) { if (point.user_id === user.id || Date.now() - Date.parse(point.updated_at) > 20000) continue; active.add(point.user_id); addMarkerForPosition(point, options.positionDisplay); } otherMarkers.forEach((marker,id) => { if (!active.has(id)) { marker.remove(); otherMarkers.delete(id); } }); } catch (error) { showError(error, "Jegeren kunne ikke hente posisjonene."); } finally { positionFetchBusy = false; }
  };

  const shopCatalog={"proximity":{"key":"proximity","name":"Proximity Alarm","role":"hunter","price":100,"rarity":"Uvanlig","icon":"🔔","desc":"Varsler når en løper er innen 50 meter i 60 sekunder."},"lastseen":{"key":"lastseen","name":"Last Seen","role":"hunter","price":125,"rarity":"Sjelden","icon":"🕘","desc":"Viser sist registrerte omtrentlige posisjon for valgt løper."},"echo":{"key":"echo","name":"Echo","role":"hunter","price":125,"rarity":"Sjelden","icon":"🔊","desc":"To kartglimt med 5 sekunders mellomrom."},"scanner":{"key":"scanner","name":"Scanner","role":"hunter","price":175,"rarity":"Episk","icon":"🔍","desc":"Skanner 150 meter rundt deg i 15 sekunder."},"heatmap":{"key":"heatmap","name":"Heatmap","role":"hunter","price":175,"rarity":"Episk","icon":"🌡️","desc":"Viser hvilket kartområde som har flest løpere."},"radar":{"key":"radar","name":"Radar","role":"hunter","price":175,"rarity":"Episk","icon":"📡","desc":"Viser omtrent hvor nærmeste løper er."},"gpsglimt":{"key":"gpsglimt","name":"GPS-glimt","role":"hunter","price":250,"rarity":"Legendarisk","icon":"🛰️","desc":"Velg én løper og se posisjonen i 10 sekunder."},"nuke":{"key":"nuke","name":"Nuke","role":"hunter","price":250,"rarity":"Legendarisk","icon":"💥","desc":"Viser alle løperne i 15 sekunder."},"fakepackage":{"key":"fakepackage","name":"Falsk pakke","role":"hunter","price":125,"rarity":"Sjelden","icon":"📦","desc":"Plasser en falsk pakke på kartet. Du varsles når den åpnes."},"sixth":{"key":"sixth","name":"Sixth Sense","role":"runner","price":100,"rarity":"Uvanlig","icon":"🧠","desc":"Varsler når jegeren er innen 50 meter i 60 sekunder."},"gut":{"key":"gut","name":"Gut Feeling","role":"runner","price":100,"rarity":"Uvanlig","icon":"🧭","desc":"Viser retningen til nærmeste jeger."},"decoy":{"key":"decoy","name":"Decoy / Falsk prikk","role":"runner","price":125,"rarity":"Sjelden","icon":"🎯","desc":"Viser en forskjøvet prikk ved neste avsløring i 20 sekunder."},"undercover":{"key":"undercover","name":"Undercover","role":"runner","price":125,"rarity":"Sjelden","icon":"🥸","desc":"Skjuler navnet ditt ved avsløring i 30 sekunder."},"camouflage":{"key":"camouflage","name":"Camouflage","role":"runner","price":175,"rarity":"Episk","icon":"🌿","desc":"Gjør kartposisjonen din grovere i 30 sekunder."},"silent":{"key":"silent","name":"Silent","role":"runner","price":175,"rarity":"Episk","icon":"🤫","desc":"Skjuler deg fra avsløring i 30 sekunder."},"mirror":{"key":"mirror","name":"Mirror","role":"runner","price":250,"rarity":"Legendarisk","icon":"🪞","desc":"Viser en ekstra falsk prikk ved avsløring i 30 sekunder."},"mystery":{"key":"mystery","name":"Mysteriepakke","role":"both","price":80,"rarity":"Tilfeldig","icon":"🎁","desc":"Tilfeldig vare for rollen din. 20 % sjanse for ingenting."}};
  const legacyItems={hide:"Skjult posisjon",shield:"Skjold",headstart:"Skjult forsprang"};
  const shopItems={extra_life:"Ekstra liv",...Object.fromEntries(Object.values(shopCatalog).map(x=>[x.key,x.name])),...legacyItems,...{"ping":"Ping","pulse":"Pulse","track":"Track","reveal":"Reveal","warning":"Varsler","falsetrail":"False Trail"}};
  const shopIcons={...Object.fromEntries(Object.values(shopCatalog).map(x=>[x.key,x.icon])),extra_life:"❤️"};
  const shopDistance=(a,b)=>haversine(a,{lat:Number(b.lat),lng:Number(b.lng)});
  const drawShop=(point,layer)=>{
    if(!Number.isFinite(Number(point.lat))||!Number.isFinite(Number(point.lng)))return;
    window.L.circle([point.lat,point.lng],{radius:10,color:"#f2c94c",weight:3,fillColor:"#f2c94c",fillOpacity:.18,interactive:false}).addTo(layer);
    window.L.marker([point.lat,point.lng],{icon:window.L.divIcon({className:"",html:"<span style='font-size:26px'>🏪</span>",iconSize:[30,30],iconAnchor:[15,15]})}).addTo(layer);
  };
  const closeShop=()=>{if(shopPanel)shopPanel.hidden=true;};
  const makeShopPanel=()=>{
    if(shopPanel)return shopPanel;
    const style=document.createElement("style");
    style.textContent=`
      #funrun-shop-button{position:fixed;bottom:calc(18px + env(safe-area-inset-bottom));left:12px;z-index:100;min-height:46px;background:#f2c94c;color:#182018;border:0;border-radius:12px;font-weight:800;padding:10px 16px}
      #funrun-coins{position:fixed;top:calc(10px + env(safe-area-inset-top));left:70px;z-index:61;min-height:48px;display:flex;align-items:center;gap:7px;background:#111a15ed;color:#f2c94c;border:1px solid #f2c94c;border-radius:14px;padding:8px 12px;font:800 17px system-ui;box-shadow:0 4px 18px #0008;pointer-events:none}
      @media(max-width:520px){#funrun-coins{left:64px;min-height:44px;padding:6px 9px;font-size:15px}}
      #funrun-coins[hidden]{display:none!important}
      #funrun-bag-button{position:fixed;bottom:calc(18px + env(safe-area-inset-bottom));right:12px;z-index:100;background:#203128;color:#fff;border:1px solid #8be1a8;border-radius:12px;padding:10px 14px;min-height:46px}
      #funrun-bag-button[hidden],#funrun-shop-button[hidden],#funrun-shop-panel[hidden]{display:none!important}
      #funrun-shop-panel{position:fixed;inset:0;z-index:2100;overflow:auto;background:radial-gradient(ellipse at top,#344531 0%,#14221b 52%);color:#f4f7f3;padding:calc(18px + env(safe-area-inset-top)) 16px calc(22px + env(safe-area-inset-bottom));font-family:system-ui,sans-serif}
      #funrun-shop-panel .shop-inner{max-width:540px;margin:auto}
      #funrun-shop-panel .shop-header{display:flex;align-items:center;justify-content:space-between;gap:12px}
      #funrun-shop-panel .shop-kicker{font-size:11px;letter-spacing:.15em;color:#f2c94c;font-weight:900;margin:0}
      #funrun-shop-panel h1{font-size:clamp(32px,8vw,46px);margin:3px 0 10px}
      #funrun-shop-panel #shop-coins{display:inline-block;color:#f2c94c;background:#252719;border:1px solid #79672c;border-radius:12px;padding:8px 12px;font-weight:850;margin:0 0 15px}
      #funrun-shop-panel .shop-row{position:relative;background:#203128;border:1px solid #405448;border-radius:16px;padding:13px;min-width:0}
      #funrun-shop-panel #shop-stock{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
      #funrun-shop-panel .shop-icon{font-size:28px;line-height:1;overflow:hidden;display:grid;place-items:center;background:#14221b;border:1px solid #405448;border-radius:12px;width:50px;height:50px;margin-bottom:9px}
      #funrun-shop-panel .shop-row strong{display:block;font-size:16px;overflow-wrap:anywhere}
      #funrun-shop-panel .shop-row p{font-size:13px;color:#c8d7cd;margin:5px 0}
      #funrun-shop-panel .shop-actions{display:flex;gap:6px;align-items:center;margin-top:9px;flex-wrap:wrap}
      #funrun-shop-panel button{padding:8px 11px;min-height:40px;border-radius:10px}
      #funrun-shop-panel .shop-actions button{flex:1;background:#8ce5ad;color:#102016;border:0;font-weight:800}
      #funrun-shop-panel button:disabled{opacity:.48}
      #funrun-shop-panel input[type=number]{width:55px;background:#17251c;color:white;border:1px solid #405448;border-radius:8px;padding:7px}
      #funrun-shop-panel .sale{color:#f2c94c;font-weight:800}
      #funrun-shop-panel .shop-badge{display:inline-block;background:#f2c94c;color:#28220d;border-radius:8px;padding:3px 7px;font-size:11px;font-weight:900;margin-bottom:6px}
      #funrun-shop-panel #shop-inventory{display:grid;gap:8px}
      #funrun-shop-panel #shop-close{background:#203128;color:#fff;border:1px solid #789381}
        `;
    document.head.append(style);
    const coins=document.createElement("div");coins.id="funrun-coins";coins.hidden=true;coins.setAttribute("aria-label","Dine koin");document.body.append(coins);
    const bag=document.createElement("button");bag.id="funrun-bag-button";bag.type="button";bag.textContent="🎒 Sekk";bag.hidden=true;document.body.append(bag);
    bag.addEventListener("click",()=>{activeShopIndex=null;shopPanel.hidden=false;renderShopPanel();updateShop(true);});
    const btn=document.createElement("button");btn.id="funrun-shop-button";btn.type="button";btn.hidden=true;btn.textContent="🏪 Åpne shop";document.body.append(btn);
    shopPanel=document.createElement("section");shopPanel.id="funrun-shop-panel";shopPanel.hidden=true;shopPanel.setAttribute("aria-label","FunRun Shop");
    shopPanel.innerHTML='<div class="shop-inner"><div class="shop-header"><div><p class="shop-kicker">FUNRUN</p><h1>🏪 Shop</h1></div><button id="shop-close" type="button">✕ Lukk</button></div><p id="shop-coins"></p><div id="shop-stock"></div><h2>🎒 Sekken din</h2><div id="shop-inventory"></div><p id="shop-message" role="status"></p></div>';
    document.body.append(shopPanel);
    btn.addEventListener("click",()=>{if(!currentPosition)return;activeShopIndex=nearbyShop()?.index??null;shopPanel.hidden=false;renderShopPanel();updateShop(true);});
    shopPanel.querySelector("#shop-close").addEventListener("click",closeShop);
    return shopPanel;
  };
  let activeShopIndex=null;
  const nearbyShop=()=>currentPosition&&shopState?.shops?.find(p=>shopDistance(currentPosition,p)<=10);
  const renderShopPanel=()=>{
    if(!shopPanel||shopPanel.hidden||!shopState)return;
    const sh=activeShopIndex===null?null:shopState.shops.find(p=>p.index===activeShopIndex);
    if(sh)activeShopIndex=sh.index;
    shopPanel.querySelector("#shop-coins").textContent="🪙 "+shopState.coins+" koin";
    const stock=shopPanel.querySelector("#shop-stock");
    const quantities=Object.fromEntries(Array.from(stock.querySelectorAll("[data-item]")).map(el=>[el.dataset.item,el.value]));
    stock.replaceChildren();
    if(!sh)stock.textContent="Varer kjøpes i en shop på kartet.";
    if(sh&&!Object.keys(shopState.catalog||{}).length)stock.textContent="Shoppen har ingen varer akkurat nå.";
    if(sh)for(const [key,item] of Object.entries(shopCatalog).filter(([key,item])=>Object.hasOwn(shopState.catalog||{},key)&&(item.role==="both"||item.role===currentRole()))){
      const price=shopState.catalog[key],cost=sh.sale===key?Math.ceil(price/2):price;
      const row=document.createElement("div");row.className="shop-row";row.style.borderTop="3px solid "+({Vanlig:"#aeb8b4",Uvanlig:"#55c881",Sjelden:"#57a7ff",Episk:"#b17afa",Legendarisk:"#f2c94c","Tilfeldig":"#f2c94c"}[item.rarity]||"#aeb8b4");
      const icon=document.createElement("div");icon.className="shop-icon";icon.textContent=Array.from(item.icon||"🎒").length<=4?item.icon:"🎒";row.append(icon);
      if(sh.sale===key){const badge=document.createElement("span");badge.className="shop-badge";badge.textContent="🔥 50 %";row.append(badge);}
      const title=document.createElement("strong");title.textContent=item.name;row.append(title);
      const desc=document.createElement("p");desc.textContent=item.rarity+" · "+cost+" koin";row.append(desc);
      const info=document.createElement("p");info.textContent=item.desc;row.append(info);
      const actions=document.createElement("div");actions.className="shop-actions";
      const select=document.createElement("input");select.type="number";select.min="1";select.max="100";select.step="1";select.value=quantities[key]||"1";select.setAttribute("aria-label","Antall "+item.name);select.dataset.item=key;
      const buy=document.createElement("button");buy.type="button";buy.textContent="Kjøp";buy.disabled=shopState.coins<cost;
      buy.addEventListener("click",async()=>{const amount=Number(select.value);if(!Number.isInteger(amount)||amount<1||amount>100){shopPanel.querySelector("#shop-message").textContent="Velg 1–100.";return;}buy.disabled=true;try{shopState=await callRpc("funrun_shop_buy",{p_room_id:roomId,p_shop_index:sh.index,p_item:key,p_quantity:amount});renderShopPanel();shopPanel.querySelector("#shop-message").textContent="Kjøpet er gjennomført.";}catch(e){shopPanel.querySelector("#shop-message").textContent=e.message||"Kunne ikke kjøpe varen.";buy.disabled=false;}});
      actions.append(select,buy);row.append(actions);stock.append(row);
    }
    const inv=shopPanel.querySelector("#shop-inventory");inv.replaceChildren();
    let any=false;
    for(const [key,label] of Object.entries(shopItems)){
      const n=Number(shopState.inventory[key]||0);if(!n)continue;any=true;
      const row=document.createElement("div");row.className="shop-row";row.textContent=(shopIcons[key]||"🎒")+" "+label+" × "+n+" ";
      if(key==="extra_life")row.append(document.createTextNode("(brukes automatisk når du blir tatt)"));
      else if(shopState.locks?.some(k=>["bag_lock","both_lock"].includes(k)))row.append(document.createTextNode("(sekken er låst)"));
      else if(key==="shield")row.append(document.createTextNode("(brukes automatisk ved sonebrudd)"));
      else {
        const use=document.createElement("button");use.type="button";use.textContent="Bruk";
        let targetSelect=null;
        if(key==="gpsglimt"||key==="lastseen"){
          targetSelect=document.createElement("select");targetSelect.setAttribute("aria-label","Velg løper");
          const placeholder=document.createElement("option");placeholder.value="";placeholder.textContent="Velg løper";targetSelect.append(placeholder);
          for(const m of members.filter(m=>roles.some(r=>r.user_id===m.user_id&&r.role==="runner"))){const opt=document.createElement("option");opt.value=m.user_id;opt.textContent=m.display_name;targetSelect.append(opt);}
          row.append(targetSelect);use.disabled=true;targetSelect.addEventListener("change",()=>{use.disabled=!targetSelect.value;});
        }
        use.addEventListener("click",async()=>{use.disabled=true;try{
          const result=await callRpc("funrun_use_item",{p_room_id:roomId,p_item:key,p_target:targetSelect?.value||null});
          shopState=result.state;renderShopPanel();closeShop();setStatus(result.effect);const toast=$("#game-toast");toast.hidden=false;toast.textContent=result.effect;shopFetchAt=0;syncPositions();renderGameMap();
        }catch(e){shopPanel.querySelector("#shop-message").textContent=e.message||"Kunne ikke bruke varen.";use.disabled=false;}});
        row.append(use);
      }
      inv.append(row);
    }
    if(!any)inv.textContent="Du har ingen varer ennå.";
  };
  let insightBusy=false,lastInsight="";
  const updateShop=async(force=false)=>{
    if(room?.phase!=="live"||(!room.game_options?.shopEnabled&&!room.game_options?.packagesEnabled)){clearPackageHunters();const b=$("#funrun-shop-button");if(b)b.hidden=true;const bag=$("#funrun-bag-button");if(bag)bag.hidden=true;const coins=$("#funrun-coins");if(coins)coins.hidden=true;closeShop();return;}
    makeShopPanel();
    const button=$("#funrun-shop-button");
    const near=room.game_options?.shopEnabled && nearbyShop();button.hidden=!near||shopState?.locks?.some(k=>["shop_lock","both_lock"].includes(k));
    const bag=$("#funrun-bag-button");if(bag)bag.hidden=!shopState||!Object.values(shopState.inventory||{}).some(n=>Number(n)>0);
    if(shopPanel&&!shopPanel.hidden&&activeShopIndex!==null&&!near)closeShop();
    if(shopBusy||(!force&&Date.now()-shopFetchAt<5000))return;
    shopBusy=true;shopFetchAt=Date.now();
    try{
      const old=JSON.stringify([shopState?.shops||[],shopState?.fakepackages||[]]);
      shopState=await callRpc("funrun_shop_state",{p_room_id:roomId});
      await syncPackageHunters();
      button.hidden=!room.game_options?.shopEnabled||!nearbyShop()||shopState.locks?.some(k=>["shop_lock","both_lock"].includes(k));
      const coins=$("#funrun-coins");if(coins){coins.hidden=false;coins.textContent="🪙 "+shopState.coins+" koin";}
      const bag=$("#funrun-bag-button");if(bag)bag.hidden=!Object.values(shopState.inventory||{}).some(n=>Number(n)>0);
      if(old!==JSON.stringify([shopState.shops||[],shopState.fakepackages||[]]))renderGameMap();
      if(shopPanel&&!shopPanel.hidden&&old!==JSON.stringify([shopState.shops||[],shopState.fakepackages||[]]))renderShopPanel();
      if(((shopState.effects||[]).length || room.game_options?.packagesEnabled) && !insightBusy){insightBusy=true;try{const messages=await callRpc("funrun_shop_insight",{p_room_id:roomId});const msg=(messages||[]).join(" · ");if(msg&&msg!==lastInsight){const toast=$("#game-toast");toast.hidden=false;toast.textContent=msg;}lastInsight=msg;}finally{insightBusy=false;}}
    }catch(e){button.hidden=true;}
    finally{shopBusy=false;}
  };

  const renderGameMap = () => {
    ensureGameMap();
    if (!gameMap || !gameLayers || !room) return;
    gameLayers.clearLayers();
    const options = { ...DEFAULT_OPTIONS, ...(room.game_options || {}) };
    const zone = Array.isArray(options.zone) ? options.zone : [];
    if (zone.length >= 3) window.L.polygon(zone.map(p => [p.lat,p.lng]), { color:"#28a86a", weight:3, fillColor:"#28a86a", fillOpacity:.08, dashArray:"8 5" }).addTo(gameLayers);
    if(options.shopEnabled) (shopState?.shops||[]).forEach(p=>drawShop(p,gameLayers));
    (shopState?.fakepackages||[]).forEach(p=>{window.L.circle([p.lat,p.lng],{radius:PACKAGE_RADIUS_METERS,color:"#f2c94c",weight:3,fillOpacity:.18}).addTo(gameLayers);window.L.marker([p.lat,p.lng],{icon:window.L.divIcon({className:"",html:"<span style='font-size:24px'>📦</span>",iconSize:[28,28],iconAnchor:[14,14]})}).addTo(gameLayers);});
    if (options.packagesEnabled) packages.filter(p => !p.claimed_at).forEach(p => {
      window.L.circle([p.lat,p.lng], { radius:PACKAGE_RADIUS_METERS, color:"#f2c94c", weight:3, fillColor:"#f2c94c", fillOpacity:.18 }).addTo(gameLayers);
      window.L.marker([p.lat,p.lng], { icon:window.L.divIcon({ className:"", html:"<span style='font-size:24px'>📦</span>", iconSize:[28,28], iconAnchor:[14,14] }) }).addTo(gameLayers);
    });
    if (currentPosition) { if (!ownMarker) ownMarker = window.L.circleMarker([currentPosition.lat,currentPosition.lng], { radius:9, color:"#fff", weight:3, fillColor:"#1685f8", fillOpacity:1 }).bindTooltip("Du", { permanent:true, direction:"top" }).addTo(gameMap); else ownMarker.setLatLng([currentPosition.lat,currentPosition.lng]); if (!gameMap.getBounds().contains([currentPosition.lat,currentPosition.lng])) gameMap.panTo([currentPosition.lat,currentPosition.lng]); } else if (zone.length >= 3) { const zoneKey = JSON.stringify(zone); if (zoneKey !== lastGameZoneKey) { gameMap.fitBounds(window.L.latLngBounds(zone.map(p => [p.lat,p.lng])).pad(.12), { animate:false }); lastGameZoneKey = zoneKey; } }
    window.requestAnimationFrame(() => gameMap && gameMap.invalidateSize());
  };
  const secondsText = value => Math.floor(value/60) + ":" + String(value%60).padStart(2,"0");
  const renderGame = () => {
    if (!room || !user) return;
    if(room.phase==="finished"){if(gpsWatch!==null||currentPosition)stopGps(false);if(gameTimer){clearInterval(gameTimer);gameTimer=null;}closeShop();const b=$("#funrun-shop-button");if(b)b.hidden=true;const bag=$("#funrun-bag-button");if(bag)bag.hidden=true;const coins=$("#funrun-coins");if(coins)coins.hidden=true;showResults();return;}
    const role = currentRole(), now = Date.now(), startAt = Date.parse(room.started_at || "");
    document.body.dataset.funrunRole=role||"";
    if ((role === "out" || room.phase !== "live") && (gpsWatch !== null || currentPosition || ownMarker)) stopGps(false);
    setView("game"); renderGameMap();
    let status = room.phase === "finished" ? (room.winner === "hunter" ? "Jegerlaget vant!" : room.winner === "runners" ? "Flukterne vant!" : "Runden er ferdig.") : role === "hunter" ? "Du er jeger." : role === "out" ? "Du er ute." : "Du er på flukt.";
    const remaining = room.phase === "live" && room.ends_at ? Math.max(0, Math.ceil((Date.parse(room.ends_at)-now)/1000)) : 0;
    if (room.phase === "live" && startAt > now) { status = "Forsprang — gjem dere!"; $("#timer").textContent = secondsText(Math.ceil((startAt-now)/1000)); } else $("#timer").textContent = room.phase === "live" ? secondsText(remaining) : "00:00";
    $("#game-status").textContent = status;
    const targets = roles.filter(r => r.role === "runner" && r.user_id !== user.id).map(r => members.find(m => m.user_id === r.user_id)).filter(Boolean);
    $("#tag-target").replaceChildren(...targets.map(member => { const option=document.createElement("option"); option.value=member.user_id; option.textContent=member.display_name; return option; }));
    $("#tag-target-label").hidden = room.phase !== "live" || role !== "hunter";
    $("#request-tag").hidden = room.phase !== "live" || role !== "hunter";
    $("#gps-toggle").disabled = room.phase !== "live" || role === "out" || startAt > now;
    $("#open-package").hidden = room.phase !== "live" || role !== "runner" || !currentPosition || !room.game_options?.packagesEnabled || !packages.some(p => !p.claimed_at && haversine(currentPosition,{lat:p.lat,lng:p.lng})<=PACKAGE_RADIUS_METERS);
    const incoming = requests.find(request => request.target_id === user.id && request.status === "pending");
    $("#tag-confirm").hidden = !incoming;
    if (incoming) { const hunterName = members.find(member => member.user_id === incoming.hunter_id)?.display_name || "Jegeren"; $("#tag-confirm-text").textContent = hunterName + " sier at dere tok på hverandre. Stopp og bekreft bare hvis det stemmer."; }
    if (room.phase === "finished") { $("#gps-status").textContent = "Runden er ferdig · Du gikk/løp ca. " + (distanceMeters/1000).toFixed(2) + " km · " + gpsWarnings + " GPS-varsler."; $("#gps-toggle").hidden = true; $("#request-tag").hidden = true; $("#tag-target-label").hidden = true; } else { $("#gps-toggle").hidden = false; if (startAt > now) $("#gps-status").textContent = "GPS starter når nedtellingen er ferdig."; else if (gpsWatch === null) $("#gps-status").textContent = "GPS starter automatisk. Tillat posisjon når telefonen spør."; }
    if (room.phase === "live" && !gameTimer) gameTimer = setInterval(gameTick,1000);
    if (room.phase !== "live" && gameTimer) { clearInterval(gameTimer); gameTimer=null; stopGps(false); }
    syncPositions();
    ensureLiveGps();
  };
  const queueRefresh = () => { if(refreshTimer)clearTimeout(refreshTimer); refreshTimer=setTimeout(()=>{refreshTimer=null;refreshRoom();},150); };
  const refreshRoom = async () => {
    if(!roomId||refreshBusy){refreshAgain=true;return;}
    refreshBusy=true;
    try{
      const results=await Promise.all([
        supabase.from("funrun_rooms").select("*").eq("id",roomId).maybeSingle(),
        supabase.from("funrun_members").select("user_id,display_name,joined_at").eq("room_id",roomId).order("joined_at"),
        supabase.from("funrun_roles").select("user_id,role").eq("room_id",roomId),
        supabase.from("funrun_tag_requests").select("id,room_id,hunter_id,target_id,status,created_at").eq("room_id",roomId).order("created_at",{ascending:false}),
        supabase.from("funrun_packages").select("id,room_id,lat,lng,claimed_at,claimed_by,outcome").eq("room_id",roomId)
      ]);
      for(const result of results)if(result.error)throw result.error;
      if(!results[0].data){forgetRoom();unsubscribeRoom();setStatus("Lobbyen finnes ikke lenger.");return;}
      room=results[0].data;members=results[1].data||[];roles=results[2].data||[];requests=results[3].data||[];packages=results[4].data||[];
      renderRoom(); if(room.phase==="live"||room.phase==="finished")renderGame(); setStatus("");
    }catch(error){showError(error,"Kunne ikke hente lobbyen. Sjekk internett og prøv igjen.");}finally{refreshBusy=false;if(refreshAgain){refreshAgain=false;queueRefresh();}}
  };
  setInterval(()=>{if(room?.phase==="lobby")fetchTeams();},3500);
  const subscribeRoom = async id => {
    unsubscribeRoom();roomId=id;rememberRoom(id);
    channel=supabase.channel("funrun-room-"+id)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_rooms",filter:"id=eq."+id},queueRefresh)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_members",filter:"room_id=eq."+id},queueRefresh)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_roles",filter:"room_id=eq."+id},queueRefresh)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_tag_requests",filter:"room_id=eq."+id},queueRefresh)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_positions",filter:"room_id=eq."+id},syncPositions)
      .on("postgres_changes",{event:"*",schema:"public",table:"funrun_packages",filter:"room_id=eq."+id},queueRefresh)
      .subscribe(state=>{if(state==="CHANNEL_ERROR"||state==="TIMED_OUT")setStatus("Live-oppdateringen mistet nett. Sjekk forbindelsen.");});
    setView("room");setStatus("Kobler til lobbyen …");await refreshRoom();
  };
  const createRoom = async () => { setStatus("Lager lobby …"); try{const data=await callRpc("funrun_create_room",{p_display_name:requestedName(),p_mode:"tag",p_duration_minutes:30,p_reveal_every_minutes:5,p_reveal_seconds:15});await subscribeRoom(data.room_id);}catch(error){showError(error,"Kunne ikke lage lobbyen.");} };
  const joinRoom = async () => { const code=$("#join-code").value.trim().toUpperCase(); if(!/^[A-F0-9]{8}$/.test(code)){setStatus("Lobbykoden skal være 8 bokstaver eller tall.");return;} setStatus("Blir med i lobbyen …"); try{const data=await callRpc("funrun_join_room",{p_code:code,p_display_name:requestedName()});await subscribeRoom(data.room_id);}catch(error){showError(error,"Fant ikke en åpen lobby med den koden.");} };
  const collectSettings = () => {
    const selected=$("#reveal-every").value; const revealEvery=selected==="custom"?Number($("#custom-interval").value):Number(selected);
    const minutes=Number($("#minutes").value), revealSeconds=Number($("#reveal-seconds").value); const headstart=$("#headstart-enabled").checked?Number($("#headstart-seconds").value):0;
    if(!Number.isInteger(Number($("#hunter-count").value))||Number($("#hunter-count").value)<1||Number($("#hunter-count").value)>99)throw new Error("Velg 1–99 jegere.");
    if(!Number.isInteger(minutes)||minutes<1||minutes>120)throw new Error("Runden må vare 1–120 hele minutter.");
    if(!Number.isInteger(revealEvery)||revealEvery<0||revealEvery>60)throw new Error("Kartintervallet må være 0–60 hele minutter.");
    if(!Number.isInteger(revealSeconds)||revealSeconds<1||revealSeconds>120)throw new Error("Posisjoner kan vises i 1–120 hele sekunder.");
    if($("#headstart-enabled").checked&&(!Number.isInteger(headstart)||headstart<1||headstart>3600))throw new Error("Nedtellingen må være 1–3600 hele sekunder.");
    gameOptions={...gameOptions,teamMode:"manual",hunterCount:Number($("#shuffle-count").value)||1,shopEnabled:$("#shop-enabled").checked,shops:$("#shop-enabled").checked?(gameOptions.shops||[]):[],positionDisplay:$("#position-display").value,positionPrecision:$("#position-precision").value,outsideRule:$("#outside-rule").value,packagesEnabled:$("#packages-enabled").checked,pendingPackages:gameOptions.pendingPackages||packages.filter(p=>!p.claimed_at).map(p=>({lat:p.lat,lng:p.lng}))};
    return {mode:$("#mode").value,minutes,revealEvery,revealSeconds,headstart,options:gameOptions};
  };
  const persistSettings = async () => { const settings=collectSettings(); if(!settings.options.packagesEnabled)settings.options.pendingPackages=[]; const {error}=await supabase.rpc("funrun_save_full_setup",{p_room_id:roomId,p_mode:settings.mode,p_duration_minutes:settings.minutes,p_headstart_seconds:settings.headstart,p_reveal_every_minutes:settings.revealEvery,p_reveal_seconds:settings.revealSeconds,p_game_options:settings.options,p_packages:settings.options.pendingPackages||[]}); if(error)throw error; settingsDirty=false;gameOptions.pendingPackages=[];await refreshRoom(); };
  const saveSettings = async () => { if(!roomId||!isHost())return; try{await persistSettings();setStatus("Oppsettet er lagret.");}catch(error){showError(error,"Kunne ikke lagre oppsettet.");} };
  const startRound = async () => { if(!roomId||!isHost())return; const button=$("#start-round");button.disabled=true;try{setStatus("Lagrer rundeoppsettet og starter …");await persistSettings();await callRpc("funrun_start_round",{p_room_id:roomId});await refreshRoom();setStatus("Runden har startet. GPS starter automatisk når runden begynner.");}catch(error){showError(error,"Kunne ikke starte runden.");}finally{if(room?.phase==="lobby")renderRoom();} };
  const haversine = (a,b) => { const rad=n=>n*Math.PI/180,R=6371000,dLat=rad(b.lat-a.lat),dLng=rad(b.lng-a.lng); const value=Math.sin(dLat/2)**2+Math.cos(rad(a.lat))*Math.cos(rad(b.lat))*Math.sin(dLng/2)**2; return R*2*Math.atan2(Math.sqrt(value),Math.sqrt(1-value)); };
  const insideZone = (point,polygon) => { if(!polygon||polygon.length<3)return true; let inside=false; for(let i=0,j=polygon.length-1;i<polygon.length;j=i++){const a=polygon[i],b=polygon[j];const intersects=((a.lng>point.lng)!==(b.lng>point.lng))&&(point.lat<(b.lat-a.lat)*(point.lng-a.lng)/(b.lng-a.lng||1e-12)+a.lat);if(intersects)inside=!inside;}return inside; };
  const distanceToBoundary = (point,polygon) => { if(!polygon||polygon.length<2)return Infinity; const mLat=111320,mLng=111320*Math.cos(point.lat*Math.PI/180);let best=Infinity;for(let i=0;i<polygon.length;i++){const a=polygon[i],b=polygon[(i+1)%polygon.length],ax=(a.lng-point.lng)*mLng,ay=(a.lat-point.lat)*mLat,bx=(b.lng-point.lng)*mLng,by=(b.lat-point.lat)*mLat;const dx=bx-ax,dy=by-ay,t=Math.max(0,Math.min(1,-(ax*dx+ay*dy)/(dx*dx+dy*dy||1)));best=Math.min(best,Math.hypot(ax+t*dx,ay+t*dy));}return best; };
  const checkZone = point => { const polygon=room?.game_options?.zone||[];if(polygon.length<3)return;if(point.accuracy>100){if(outsideTimer){clearTimeout(outsideTimer);outsideTimer=null;}outside=false;$("#gps-status").classList.remove("alert");$("#gps-status").textContent="GPS-signalet er unøyaktig akkurat nå. Vent litt på bedre signal.";return;}const isInside=insideZone(point,polygon),near=!isInside||distanceToBoundary(point,polygon)<35;$("#gps-status").classList.toggle("alert",near);if(isInside){if(outsideTimer){clearTimeout(outsideTimer);outsideTimer=null;}outside=false;$("#gps-status").textContent=near?"Du nærmer deg grensen. Hold deg innenfor sonen.":"GPS aktiv. Du er innenfor spilleområdet.";return;}if(!outside)gpsWarnings++;$("#gps-status").textContent="Du er utenfor sonen. Gå inn igjen innen 10 sekunder.";if(!outsideTimer){outside=true;if(currentRole()!=="runner")return;outsideTimer=setTimeout(async()=>{outsideTimer=null;if(!outside||!currentPosition||insideZone(currentPosition,room?.game_options?.zone||[]))return;try{const penalty=await callRpc("funrun_apply_zone_penalty",{p_room_id:roomId});$("#gps-status").textContent=penalty==="shield"?"Skjoldet beskyttet deg mot sonebruddet.":"Du var utenfor sonen i 10 sekunder. Regelen er brukt.";await refreshRoom();}catch(error){showError(error,"Kunne ikke bruke regelen for sonegrensen.");}},10000);} };
  const checkNearbyItems = async point => { if(!room||room.phase!=="live"||currentRole()!=="runner")return;if(point.accuracy>60)return;if(room.game_options?.packagesEnabled){const pkg=packages.find(p=>!p.claimed_at&&haversine(point,{lat:p.lat,lng:p.lng})<=PACKAGE_RADIUS_METERS);if(pkg&&!packageClaimBusy.has(pkg.id)){packageClaimBusy.add(pkg.id);try{const result=await callRpc("funrun_claim_package",{p_room_id:roomId,p_package_id:pkg.id});$("#package-result").hidden=false;$("#package-result").textContent=result.level+": "+result.effect;shopFetchAt=0;await updateShop(true);await refreshRoom();}catch(error){if(!/ikke nær nok|not near/i.test(error.message||""))showError(error,"Kunne ikke åpne pakken.");}finally{packageClaimBusy.delete(pkg.id);}}} };
  const checkFakePackages=async point=>{
    if(currentRole()!=="runner"||point.accuracy>60)return;
    const pkg=(shopState?.fakepackages||[]).find(p=>haversine(point,p)<=PACKAGE_RADIUS_METERS);
    if(!pkg||packageClaimBusy.has("fake"+pkg.id))return;
    packageClaimBusy.add("fake"+pkg.id);
    try{const msg=await callRpc("funrun_open_fake_package",{p_room_id:roomId,p_id:pkg.id});const toast=$("#game-toast");toast.hidden=false;toast.textContent=msg;shopFetchAt=0;updateShop(true);}catch(_){}finally{packageClaimBusy.delete("fake"+pkg.id);}
  };
  const ensureLiveGps = () => {
    if (!roomId || room?.phase !== "live" || currentRole() === "out" || !currentRole() || Date.parse(room.started_at || "") > Date.now()) return;
    if (gpsWatch !== null || gpsAttemptedRoom === roomId) return;
    gpsAttemptedRoom = roomId;
    startGps();
  };
  const gpsError = error => { if(gpsWatch!==null&&navigator.geolocation)navigator.geolocation.clearWatch(gpsWatch);gpsWatch=null;$("#gps-toggle").textContent="Start GPS";if(error?.code!==1 && room?.phase==="live"){if(gpsRetry)clearTimeout(gpsRetry);gpsRetry=setTimeout(()=>{gpsRetry=null;gpsAttemptedRoom=null;ensureLiveGps();},8000);}if(error?.code===1)$("#gps-status").textContent="Posisjonstilgang ble avslått. Tillat posisjon for denne nettsiden i nettleseren, og prøv igjen.";else if(error?.code===2)$("#gps-status").textContent="Telefonen finner ikke posisjonen nå. Slå på posisjonstjenester og gå ut med fri sikt.";else if(error?.code===3)$("#gps-status").textContent="GPS brukte for lang tid. Prøv igjen utendørs.";else $("#gps-status").textContent="GPS kunne ikke startes. Sjekk posisjonstilgangen i nettleseren."; };
  const startGps = () => { if(!navigator.geolocation){$("#gps-status").textContent="Nettleseren støtter ikke GPS.";return;}if(!window.isSecureContext){$("#gps-status").textContent="GPS krever en sikker HTTPS-nettside.";return;}if(!roomId||room?.phase!=="live"||currentRole()==="out")return;if(Date.parse(room.started_at||"")>Date.now()){$("#gps-status").textContent="GPS blir tilgjengelig når nedtellingen er ferdig.";return;}$("#gps-status").textContent="Venter på GPS-tillatelse. Trykk Tillat når nettleseren spør.";$("#gps-toggle").textContent="Starter GPS …";try{gpsWatch=navigator.geolocation.watchPosition(async position=>{if(!roomId||room?.phase!=="live"||currentRole()==="out"){stopGps(false);return;}const point={lat:position.coords.latitude,lng:position.coords.longitude,accuracy:position.coords.accuracy};if(lastDistancePoint&&position.coords.accuracy<=100){const moved=haversine(lastDistancePoint,point);if(moved<120)distanceMeters+=moved;}if(position.coords.accuracy<=100)lastDistancePoint=point;currentPosition=point;ensureGameMap();if(gameMap){if(!ownMarker)ownMarker=window.L.circleMarker([point.lat,point.lng],{radius:9,color:"#fff",weight:3,fillColor:"#1685f8",fillOpacity:1}).bindTooltip("Du",{permanent:true,direction:"top"}).addTo(gameMap);else ownMarker.setLatLng([point.lat,point.lng]);if(!gameMap.getBounds().contains([point.lat,point.lng]))gameMap.setView([point.lat,point.lng],Math.max(gameMap.getZoom(),16));}$("#gps-toggle").textContent="Stopp GPS";checkZone(point);updateShop();const now=Date.now();if(now-lastPositionSentAt>=5000){lastPositionSentAt=now;try{await callRpc("funrun_upsert_position",{p_room_id:roomId,p_lat:point.lat,p_lng:point.lng});if(point.accuracy<=60){await checkNearbyItems(point);await checkFakePackages(point);}}catch(error){showError(error,"GPS ble ikke delt. Kontroller at du er i den aktive lobbyen.");}}},gpsError,{enableHighAccuracy:true,maximumAge:1500,timeout:25000});}catch(error){gpsWatch=null;$("#gps-toggle").textContent="Start GPS";showError(error,"GPS kunne ikke startes i denne nettleseren.");} };
  const gameTick = () => { if(!room||room.phase!=="live")return;updateShop();const now=Date.now(),startAt=Date.parse(room.started_at||"");if(startAt>now){$("#timer").textContent=secondsText(Math.ceil((startAt-now)/1000));$("#game-status").textContent="Forsprang — gjem dere!";return;}ensureLiveGps();const remaining=Math.max(0,Math.ceil((Date.parse(room.ends_at||"")-now)/1000));$("#timer").textContent=secondsText(remaining);$("#gps-toggle").disabled=currentRole()==="out"||startAt>now;if(currentRole()==="hunter")$("#game-status").textContent="Du er jeger.";else if(currentRole()==="out")$("#game-status").textContent="Du er ute.";else $("#game-status").textContent="Du er på flukt.";const shouldAdvance=remaining<=0||(Number(room.reveal_every_minutes)>0&&Date.parse(room.next_reveal_at||"")<=now);if(shouldAdvance&&now-lastAdvanceAt>1400){lastAdvanceAt=now;callRpc("funrun_advance_round",{p_room_id:roomId}).then(refreshRoom).catch(error=>showError(error));}syncPositions(); };
  const searchPlaces = async () => { const query=$("#place-search").value.trim();if(query.length<2){$("#place-status").textContent="Skriv minst to bokstaver.";return;}$("#place-status").textContent="Søker i Norge …";try{const url="https://nominatim.openstreetmap.org/search?format=jsonv2&countrycodes=no&limit=5&accept-language=no&q="+encodeURIComponent(query);const response=await fetch(url,{headers:{"Accept":"application/json"}});if(!response.ok)throw new Error("Stedssøket svarte ikke. Prøv igjen.");searchResults=await response.json();const holder=$("#place-results");holder.replaceChildren();searchResults.forEach((place,index)=>{const button=document.createElement("button");button.type="button";button.textContent=place.display_name;button.dataset.index=String(index);button.addEventListener("click",()=>{const selected=searchResults[index],center=[Number(selected.lat),Number(selected.lon)];ensureSetupMap();setupMap.setView(center,16);$("#place-search").value=selected.name||selected.display_name.split(",")[0];holder.replaceChildren();$("#place-status").textContent="Kartet er sentret på stedet.";});holder.append(button);});$("#place-status").textContent=searchResults.length?"Velg stedet du mente.":"Fant ingen steder i Norge med det navnet.";}catch(error){$("#place-status").textContent=error.message||"Stedssøket feilet.";} };

  $("#guest-form").addEventListener("submit",async event=>{event.preventDefault();const name=$("#guest-display-name").value.trim();if(name.length<2){setStatus("Skriv inn et navn på minst to tegn.");return;}const button=$("#guest-submit");button.disabled=true;setStatus("Lager gjestekonto …");try{const {error}=await supabase.auth.signInAnonymously({options:{data:{display_name:name.slice(0,24)}}});if(error)throw error;setStatus("");}catch(error){if(error?.status===429)setStatus("Mange prøver samtidig. Vent litt og prøv igjen.");else showError(error,"Kunne ikke starte som gjest.");}finally{button.disabled=false;}});
  let emailSending = false, emailCooldownUntil = 0, emailCooldownTimer = null;
  const emailButton = $("#auth-submit");
  const authMessage = error => {
    const message = String(error?.message || "");
    if (error?.status === 429 || /rate.limit|too many|security purposes/i.test(message))
      return "For mange forsøk. Vent litt før du ber om en ny lenke.";
    if (/email.*(invalid|not valid)|invalid.*email/i.test(message)) return "Kontroller e-postadressen og prøv igjen.";
    if (/fetch|network|failed to fetch/i.test(message)) return "Kunne ikke koble til innloggingen. Sjekk internett og prøv igjen.";
    if (/disabled|not enabled|not allowed|unauthorized|invalid api key/i.test(message))
      return "Innloggingen er ikke tilgjengelig akkurat nå. Kontakt den som driver FunRun.";
    return message || "Kunne ikke sende innloggingslenken. Prøv igjen.";
  };
  const updateEmailButton = () => {
    const seconds = Math.max(0, Math.ceil((emailCooldownUntil - Date.now()) / 1000));
    emailButton.disabled = emailSending || seconds > 0;
    emailButton.textContent = emailSending ? "Sender …" : seconds ? "Send ny lenke om " + seconds + " s" : "Send e-postlenke";
    if (!seconds && emailCooldownTimer) { clearInterval(emailCooldownTimer); emailCooldownTimer = null; }
  };
  $("#auth-form").addEventListener("submit", async event => {
    event.preventDefault();
    if (emailSending || Date.now() < emailCooldownUntil) return;
    const email = $("#email").value.trim();
    const name = $("#display-name").value.trim();
    if (!email) { setStatus("Skriv inn e-postadressen din."); return; }
    emailSending = true; updateEmailButton(); setStatus("Sender innloggingslenke …");
    try {
      const options = { emailRedirectTo: new URL("./live.html", location.href).href, shouldCreateUser: true };
      if (name.length >= 2) options.data = { display_name: name.slice(0,24) };
      const { error } = await supabase.auth.signInWithOtp({ email, options });
      if (error) throw error;
      emailCooldownUntil = Date.now() + 60000;
      if (!emailCooldownTimer) emailCooldownTimer = setInterval(updateEmailButton, 1000);
      setStatus("Lenken er sendt. Åpne den på telefonen du spiller på, og trykk «Det er meg» i e-posten. Sjekk søppelpost hvis den ikke kommer.");
    } catch (error) { setStatus(authMessage(error)); }
    finally { emailSending = false; updateEmailButton(); }
  });
  const selectAuthMethod = method => {const emailSelected=method==="email";$("#auth-form").hidden=!emailSelected;$("#phone-auth-panel").hidden=emailSelected;$("#email-auth-tab").classList.toggle("active",emailSelected);$("#email-auth-tab").setAttribute("aria-selected",String(emailSelected));$("#phone-auth-tab").classList.toggle("active",!emailSelected);$("#phone-auth-tab").setAttribute("aria-selected",String(!emailSelected));setStatus("");};
  $("#email-auth-tab").addEventListener("click",()=>selectAuthMethod("email"));
  $("#phone-auth-tab").addEventListener("click",()=>selectAuthMethod("phone"));
  $("#phone-form").addEventListener("submit",async event=>{event.preventDefault();const name=$("#phone-display-name").value.trim();if(name.length<2){setStatus("Skriv inn et visningsnavn på minst to tegn.");return;}try{pendingPhone=normalizePhoneNumber($("#phone-number").value);pendingPhoneName=name.slice(0,24);setStatus("Sender SMS-kode …");const {error}=await supabase.auth.signInWithOtp({phone:pendingPhone,options:{shouldCreateUser:true,data:{display_name:pendingPhoneName}}});if(error)throw error;$("#phone-sent-to").textContent="Skriv inn koden vi sendte til "+pendingPhone+".";$("#phone-form").hidden=true;$("#phone-verify-form").hidden=false;$("#phone-otp").value="";$("#phone-otp").focus();setStatus("SMS-koden er sendt.");}catch(error){showError(error,"Kunne ikke sende SMS-koden. Sjekk nummeret og prøv igjen.");}});
  $("#phone-verify-form").addEventListener("submit",async event=>{event.preventDefault();const token=$("#phone-otp").value.trim();if(!/^\d{6}$/.test(token)){setStatus("Koden skal være på 6 sifre.");return;}setStatus("Sjekker koden …");try{const {error}=await supabase.auth.verifyOtp({phone:pendingPhone,token,type:"sms"});if(error)throw error;const {data,error:nameError}=await supabase.auth.updateUser({data:{display_name:pendingPhoneName}});if(data?.user)user=data.user;pendingPhone="";pendingPhoneName="";if(nameError)setStatus("Du er logget inn, men visningsnavnet kunne ikke lagres.");else setStatus("");}catch(error){showError(error,"Koden stemmer ikke eller har gått ut. Be om en ny kode.");}});
  $("#change-phone").addEventListener("click",()=>{pendingPhone="";pendingPhoneName="";$("#phone-verify-form").hidden=true;$("#phone-form").hidden=false;$("#phone-number").focus();setStatus("");});
  $("#sign-out").addEventListener("click",async()=>{forgetRoom();if(roomId){try{await callRpc("funrun_leave_room",{p_room_id:roomId});}catch(_){}}unsubscribeRoom();await supabase.auth.signOut();});
  $("#create-room").addEventListener("click",createRoom);$("#join-room").addEventListener("click",joinRoom);
  $("#copy-code").addEventListener("click",async()=>{try{await navigator.clipboard.writeText(room?.code||"");setStatus("Lobbykoden er kopiert.");}catch(_){setStatus("Del lobbykoden: "+(room?.code||""));}});
  $("#save-settings").addEventListener("click",saveSettings);$("#start-round").addEventListener("click",startRound);
  $("#leave-room").addEventListener("click",async()=>{if(roomId){try{await callRpc("funrun_leave_room",{p_room_id:roomId});}catch(error){showError(error);return;}}forgetRoom();unsubscribeRoom();setStatus("");});
  $("#headstart-enabled").addEventListener("change",()=>{$("#headstart-wrap").hidden=!$("#headstart-enabled").checked;settingsDirty=true;});
  $("#reveal-every").addEventListener("change",()=>{$("#custom-interval-wrap").hidden=$("#reveal-every").value!=="custom";settingsDirty=true;});
  $("#mode").addEventListener("change",()=>{settingsDirty=true;renderMapSummary();});
  $("#shop-enabled").addEventListener("change",()=>{gameOptions.shopEnabled=$("#shop-enabled").checked;settingsDirty=true;renderSetupMap();});
  $("#packages-enabled").addEventListener("change",()=>{gameOptions.packagesEnabled=$("#packages-enabled").checked;settingsDirty=true;renderMapSummary();renderSetupMap();});
  ["minutes","headstart-seconds","custom-interval","reveal-seconds","position-display","position-precision","outside-rule"].forEach(id=>{const node=$("#"+id);if(!node)return;node.addEventListener("input",()=>{settingsDirty=true;renderMapSummary();});node.addEventListener("change",()=>{settingsDirty=true;renderMapSummary();});});
  document.querySelectorAll("[data-map-tool]").forEach(button=>button.addEventListener("click",()=>{if(button.dataset.mapTool==="shop"&&!$("#shop-enabled").checked){setStatus("Slå på shop først.");return;}if(button.dataset.mapTool==="package"&&!$("#packages-enabled").checked){setStatus("Slå på pakker i rundeoppsettet først.");return;}setMapTool(button.dataset.mapTool);}));
  $("#undo-map-point").addEventListener("click",()=>{if(mapTool==="zone")gameOptions.zone.pop();else if(mapTool==="shop")(gameOptions.shops||[]).pop();else if(mapTool==="package")gameOptions.pendingPackages.pop();settingsDirty=true;renderSetupMap();renderMapSummary();});
  $("#clear-map-points").addEventListener("click",()=>{if(mapTool==="zone")gameOptions.zone=[];else if(mapTool==="shop")gameOptions.shops=[];else if(mapTool==="package")gameOptions.pendingPackages=[];settingsDirty=true;renderSetupMap();renderMapSummary();});
  $("#finish-map-edit").addEventListener("click",()=>{mapTool=null;document.querySelectorAll("[data-map-tool]").forEach(button=>button.classList.remove("selected"));$("#map-instructions").textContent="Kartredigeringen er ferdig.";});
  $("#search-place").addEventListener("click",searchPlaces);$("#place-search").addEventListener("keydown",event=>{if(event.key==="Enter"){event.preventDefault();searchPlaces();}});
  $("#gps-toggle").addEventListener("click",()=>gpsWatch===null?startGps():stopGps());
  $("#back-to-lobby").addEventListener("click",()=>{if(room?.phase==="live"){setStatus("Runden pågår. Bruk Forlat lobby bare hvis du vil slutte.");return;}setView("room");});
  $("#request-tag").addEventListener("click",async()=>{const targetId=$("#tag-target").value;if(!targetId||currentRole()!=="hunter")return;$("#request-tag").disabled=true;try{await callRpc("funrun_request_tag",{p_room_id:roomId,p_target_id:targetId});$("#game-toast").hidden=false;$("#game-toast").textContent="Begge må stoppe. Venter på bekreftelse fra spilleren.";}catch(error){showError(error,"Kunne ikke sende beskjed.");}finally{$("#request-tag").disabled=false;}});
  $("#tag-confirm-button").addEventListener("click",async()=>{const incoming=requests.find(request=>request.target_id===user?.id&&request.status==="pending");if(!incoming)return;$("#tag-confirm-button").disabled=true;try{await callRpc("funrun_confirm_tag",{p_request_id:incoming.id});setStatus("Du bekreftet at du ble tatt.");await refreshRoom();}catch(error){showError(error,"Kunne ikke bekrefte.");}finally{$("#tag-confirm-button").disabled=false;}});
  $("#open-package").addEventListener("click",async()=>{if(currentPosition)await checkNearbyItems(currentPosition);});
  window.addEventListener("beforeunload",()=>{if(gpsWatch!==null&&navigator.geolocation)navigator.geolocation.clearWatch(gpsWatch);});
  const restoreActiveRoom = async () => {
    const id=rememberedRoom();
    if(!id||roomId||restoringRoom||!user||!/^[0-9a-f-]{36}$/i.test(id))return;
    restoringRoom=true;
    try{
      const {data,error}=await supabase.from("funrun_rooms").select("id,phase").eq("id",id).maybeSingle();
      if(error)throw error;
      if(!data){forgetRoom();return;}
      await subscribeRoom(id);
    }catch(_){setStatus("Kunne ikke koble til runden. Prøver igjen når du er på nett. Lobbykoden er fortsatt lagret.");}
    finally{restoringRoom=false;}
  };
  let wakingRoom=false;
  const resumeRoom = async () => {
    if(document.visibilityState!=="visible"||!user||wakingRoom)return;
    if(!roomId){await restoreActiveRoom();return;}
    wakingRoom=true;
    try{
      const id=roomId;
      if(gpsWatch!==null && navigator.geolocation)navigator.geolocation.clearWatch(gpsWatch);
      gpsWatch=null;gpsAttemptedRoom=null;lastDistancePoint=null;
      if(gpsRetry)clearTimeout(gpsRetry);gpsRetry=null;
      await subscribeRoom(id);
      if(room?.phase==="live"){ensureLiveGps();gameTick();}
    }finally{wakingRoom=false;}
  };
  document.addEventListener("visibilitychange",()=>{if(document.visibilityState==="visible")resumeRoom();});
  window.addEventListener("pageshow",()=>{if(document.visibilityState==="visible")resumeRoom();});
  window.addEventListener("online",()=>resumeRoom());
  const applySession = session => {
    const nextUser = session?.user || null;
    const changed = user?.id !== nextUser?.id;
    user = nextUser;
    if (user) {
      authGate.hidden = true; appView.hidden = false;
      $("#signed-in-as").textContent = currentName();
      if (changed) { setView("home"); setStatus(""); setTimeout(restoreActiveRoom,0); }
    } else {
      if (changed) unsubscribeRoom();
      authGate.hidden = false; appView.hidden = true;
    }
  };
  supabase.auth.onAuthStateChange((_event, session) => { applySession(session); });
  supabase.auth.getSession().then(({data,error}) => {
    if (error) setStatus("Kunne ikke hente innloggingen. Last inn siden på nytt.");
    if (data?.session) applySession(data.session);
  }).catch(() => setStatus("Kunne ikke hente innloggingen. Last inn siden på nytt."));
}
