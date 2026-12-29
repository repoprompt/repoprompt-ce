// Run with node --test and Playwright on NODE_PATH. No network, CE or account required.
const {test, before, after} = require("node:test");
const assert = require("node:assert/strict");
const {readFileSync} = require("node:fs");
const {join} = require("node:path");
const {chromium,webkit} = require("playwright");
const html = readFileSync(join(__dirname,"../../AppResources/MCPApps/workspace.html"),"utf8");
const selected = "AAAA0000-0000-4000-8000-000000000001";
const alternate = "BBBB0000-0000-4000-8000-000000000002";
let browser;
before(async () => {
  const engine = process.env.RPCE_PANEL_BROWSER || "chromium";
  assert.ok(["chromium","webkit"].includes(engine),"Expected chromium or webkit");
  browser = engine === "webkit" ? await webkit.launch()
    : await chromium.launch({executablePath:process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH});
});
after(async () => { await browser?.close(); });

// Executed exclusively in the fixture's parent frame. The child is the actual
// packaged HTML, with a unique origin and no same-origin test shortcuts.
function serve({html, selected, alternate, options}) {
  const iframe = document.querySelector("iframe");
  const root = "/Projects/Atlas";
  const workspace = "ABCD0000-0000-4000-8000-000000000001";
  const windows = [
    {window_id:3,is_current_window:true,active_context_id:selected,workspace:{id:workspace,name:"Atlas"},tabs:[{name:"API migration",context_id:selected,repo_paths:[root]}]},
    {window_id:4,workspace:{id:"Other",name:"Sample"},tabs:[{name:"Review",context_id:alternate,repo_paths:["/Projects/Other"]}]}
  ];
  for (let i=1;i<(options.tabCount || 1);i++) {
    windows[0].tabs.unshift({name:"Background session " + i,context_id:"session-" + i,repo_paths:[root]});
  }
  if (options.noActive) delete windows[0].active_context_id;
  if (options.multiRoot) windows[0].tabs[0].repo_paths.push("/Projects/Lib");
  if (options.empty) windows.length = 0;
  const host = window.fixture = {
    binding:{explicit:!!options.bound,run_scoped:!!options.fixed,context_id:alternate,workspace_id:"Other",window_id:4},
    windows, turns:options.turns, bootstrap:null, calls:[], delivered:[], errors:[], events:[], removed:false, body:"func load() throws { try client.read() }",
    files:[
      {path:"Atlas/Sources/Network/Client.swift",render_mode:"full",tokens:6421},
      {path:"Atlas/Tests/Network/ClientTests.swift",render_mode:"slice",tokens:1190,ranges:[{start_line:23,end_line:71}]},
      {path:"Atlas/Sources/Network/Endpoint.swift",render_mode:"codemap",tokens:273,is_auto:true}
    ],
    tools:["bind_context","workspace_context","manage_selection","file_search","get_file_tree","read_file","get_code_structure",
      "git","agent_manage","oracle_utils","oracle_chat_log","open_repoprompt_workspace"].filter(name => name !== options.disabled),
    send(payload) { iframe.contentWindow.postMessage({jsonrpc:"2.0",...payload},"*"); }
  };
  if (options.saved && options.disabled !== "manage_workspaces") host.tools.push("manage_workspaces");
  const birch = "CDEF0000-0000-4000-8000-000000000003";
  const saved = (id,name,rest={}) => ({id,name,is_hidden:false,repo_paths:["/Projects/"+name],
    root_count:1,showing_window_ids:[],...rest});
  host.saved = [saved(birch,"Birch"),saved(workspace,"Already open",{showing_window_ids:[3]}),
    saved(selected,"Archived",{is_hidden:true}),saved("not-a-uuid","Bad ID")];
  for (let i=1;i<=options.savedCount;i++) {
    host.saved.push(saved("BBDD0000-0000-4000-8000-" + String(i).padStart(12,"0"),"Saved " + i));
  }
  function tool(name,args) {
    if (name === "manage_workspaces") {
      if (args.action === "list") return {status:"ok",action:"list",workspaces:host.saved};
      if (args.action !== "switch" || args.workspace !== birch.toLowerCase() || !args.open_in_new_window || args.window_id) {
        throw new Error("Unexpected global operation");
      }
      host.saved[0].showing_window_ids = [7];
      for (const w of windows) w.is_current_window = false;
      const id = "CCBB0000-0000-4000-8000-000000000003";
      windows.push({window_id:7,is_current_window:true,active_context_id:id,workspace:{id:birch,name:"Birch"},
        tabs:[{name:"Sources",context_id:id,repo_paths:["/Projects/Birch"]}]});
      if (host.lostOpen) throw new Error("Lost open confirmation");
      return {status:"ok",action:"switch",window_id:host.wrongWindow ? 8 : 7};
    }
    if (name === "bind_context") {
      if (args.op === "list") return {windows, binding:host.binding};
      if (args.op !== "bind" || ![selected,alternate].includes(args.context_id)) throw new Error("Unexpected binding call");
      host.binding = {explicit:true,run_scoped:false,context_id:args.context_id,
        workspace_id:args.context_id === selected ? workspace : "Other",window_id:args.context_id === selected ? 3 : 4};
      if (host.lostSwitch) throw new Error("Lost switch confirmation");
      return {binding:host.binding};
    }
    if (name === "workspace_context") {
      const files = args.context_id === alternate ? [] : host.files;
      const snapshot = {
        token_accounting:{status:host.stale ? "stale" : "fresh",refresh_pending:!!host.stale,incomplete_components:host.missing},
        prompt:args.include.includes("prompt") && !host.emptyPrompt ? "Private CE prompt" : "",
        selection:{files,total_tokens:files.reduce((sum,f) => sum + f.tokens,0)},
        code_structure:{pending_paths:host.pendingPaths,content:"struct Endpoint { let url: URL }",file_count:host.noMapCount ? undefined : 1,omitted_total:host.omitted ? 2 : 0}
      };
      if (!args.include.includes("code")) delete snapshot.code_structure;
      if (args.include.includes("files")) {
        const prefix = args.path_display === "full" ? "/Users/ce/Documents/" : "";
        snapshot.file_blocks = files.filter(f => f.render_mode !== "codemap").map(f => "File: " + prefix + f.path + "\n" + host.body);
        if (host.incomplete) snapshot.file_blocks.pop();
      }
      return snapshot;
    }
    if (name === "file_search") return {
      path_match_lines:["Atlas/Sources/Parser.swift"], limit_hit:true,
      content_match_groups:[{path:root + "/Sources/Parser.swift",lines:[{line_number:44,line_text:"<img src=x onerror=alert(1)>"}]}]
    };
    if (name === "read_file") return {first_line:args.start_line,last_line:args.start_line + args.limit-1,total_lines:412,content:host.body};
    if (name === "get_code_structure" && host.pendingIndex) return {
      status:"pending",files:[],roots:[{issues:[{code:"graph_indexing",message:"The root-local committed graph is still being initialized."}]}]
    };
    if (name === "get_code_structure" && host.stoppedIndex) return {
      status:"unavailable",files:[],issues:[],
      roots:[{root,index:{state:"stopped",reason:"graph_retry_exhausted"},status:"unavailable",
        seeds:[{path:"Atlas/Sources/Parser.swift",state:"not_indexed"}],edges:[],nodes:[],
        issues:[{code:"graph_retry_exhausted",message:"Code Map indexing stopped after repeated retries."}]}]
    };
    if (name === "get_code_structure") return {
      status:host.indexReady ? "ok" : "partial",files:[{path:"Atlas/Sources/Parser.swift",role:"seed",depth:0,reached_by:[],tokens:34,
        content:"File: Atlas/Sources/Parser.swift\nMethods:\n  - L44: func parse<T>(_ input: T) -> Endpoint"}],
      roots:[{root,index:{state:"complete"},updates_pending:!host.indexReady,nodes:[{path:"Atlas/Sources/Parser.swift",depth:0,seed:true,reached_by:[]}],
        edges:[{from:"Parser.swift",to:"Endpoint.swift",symbols:[host.changedSymbols ? "NewEndpoint" : "Endpoint"],ambiguous:true}]}]
    };
    if (name === "get_file_tree") return {tree:"Sources\n└─ Parser.swift"};
    if (name === "manage_selection") {
      const path = args.paths?.[0] ?? args.slices[0].path;
      if (args.op === "preview") return {status:"preview",
        files:host.mapNotReady ? [] : [{path,render_mode:"codemap"}],
        code_structure:{pending_paths:host.mapNotReady ? [path] : []}};
      if (host.pendingPaths?.includes(path)) {
        host.pendingPaths = host.pendingPaths.filter(p => p !== path);
        if (!host.pendingPaths.length) host.missing = [];
      }
      host.files = host.files.filter(f => f.path !== path);
      if (args.op !== "remove") host.files.push({path,render_mode:args.mode === "slices" ? "slice" :
        args.mode === "codemap_only" || args.op === "demote" ? "codemap" : "full",ranges:args.slices?.[0]?.ranges,tokens:81});
      if (host.failMutation) throw new Error("The connection closed after the edit.");
      return {ok:true};
    }
    if (name === "git") {
      const files = [{status:"M",path:"Sources/Client.swift",insertions:1,deletions:1,
        hunks:[{header:"@@ -1 +1 @@",patch:host.patch || "-old\n+new"}]}];
      if (options.multipleFiles) files.push({status:"D",path:"Tests/OldTests.swift",insertions:0,deletions:1,
        hunks:[{header:"@@ -1 +0 @@",patch:"-deleted test"}]});
      for (let i=1;i<=options.diffExtra;i++) {
        files.push({status:"M",path:"New/Task"+i+".swift",hunks:[{header:"@@ -1 +1 @@",patch:"-before\n+after "+i}]});
      }
      const filtered = files.filter(file => !args.paths || args.paths.includes(file.path));
      if (args.detail === "files") filtered.forEach(file => { delete file.hunks; });
      return {diff:{oneliner:options.singular ? "1 files (+3 -1)" : filtered.length + " changed",files:filtered,compare:args.compare,
        totals:{files:filtered.length},truncated:host.incompletePatch || options.largeDiff && args.detail === "patches"}};
    }
    if (name === "agent_manage" && args.op === "list_sessions") {
      const sessions = [{session_id:"a1",name:"Inspect Client",state:"completed",agent:{id:"codex",model:"test-model"}}];
      for (let i=2;i<=Math.min(options.sessionCount,args.limit);i++) sessions.push({session_id:"s"+i,name:"Session "+i});
      return {sessions};
    }
    if (name === "agent_manage" && args.op === "get_log") {
      if (host.turns == null) return {session_id:"a1",transcript_xml:host.transcript || "<entry>Review completed</entry>"};
      const n = Math.max(0,Math.min(host.turns-args.offset,args.limit));
      const turns = Array.from({length:n},(_,i) => "<user>Turn " + (args.offset+i+1) + "</user>\n<assistant>Read &lt;img src=x&gt;</assistant>");
      return {session_id:args.session_id,transcript_xml:"<transcript>\n"+turns.join("\n")+"\n</transcript>",
        turn_offset:args.offset,returned_turn_count:n,total_turns:host.turns};
    }
    if (name === "agent_manage" && args.op === "list_workflows") return {workflows:[{name:"Review code"}]};
    if (name === "oracle_utils") return {chats:[{id:"o1",name:"Check cancellation",context_id:selected,message_count:4}]};
    if (name === "oracle_chat_log") return {chat_id:"o1",context_id:options.wrongChat ? alternate : selected,messages:[{role:"assistant",content:"Check the task handler."}]};
    throw new Error("Unexpected call " + name + " " + args.op);
  }
  const reply = (data,meta) => options.structured
    ? {structuredContent:data,content:[],_meta:meta}
    : {content:[{type:"text",text:JSON.stringify(data)}],_meta:meta};
  window.addEventListener("message",({data,source}) => {
    if (source !== iframe.contentWindow || data?.jsonrpc !== "2.0") return;
    const {id,method,params} = data;
    host.events.push(method || "response");
    try {
      if (method === "ui/initialize") {
        host.info = params;
        if (options.earlyOpener) host.send({method:"ui/notifications/tool-result",params:{
          content:[{type:"text",text:"Open the workspace panel."}],
          _meta:{"repoprompt/tools":host.tools,"repoprompt/discovery":{windows,binding:host.binding}}
        }});
        host.send({id,result:{
          protocolVersion:"2026-01-26",
          hostInfo:{name:"Isolated tests",version:"1"},
          hostCapabilities:{serverTools:{},...(options.manual ? {} : {message:{text:{}},updateModelContext:{text:{}}})},
          hostContext:{theme:options.dark ? "dark" : "light",availableDisplayModes:["inline","fullscreen"],
            ...(options.inline ? {displayMode:"inline",containerDimensions:{maxHeight:options.maxHeight}} : {})}
        }});
      } else if (method === "ui/notifications/initialized") {
        const meta = options.noMeta ? {} : {"repoprompt/tools":host.tools};
        if (!options.restored) host.send({method:"ui/notifications/tool-result",params:reply({windows,binding:host.binding},meta)});
      } else if (method === "tools/call") {
        const {name,arguments:args} = params;
        if (!host.bootstrap && name === "bind_context" && args.op === "list") host.bootstrap = params;
        else host.calls.push(params);
        if (!host.tools.includes(name) || (!["bind_context","manage_workspaces"].includes(name) && !args.context_id) || args._rawJSON !== true) {
          host.errors.push(params);
          throw new Error("Unscoped or unadvertised call.");
        }
        const target = windows.find(w => w.tabs.some(tab => tab.context_id === args.context_id));
        const meta = name === "bind_context" ? {"repoprompt/tools":host.tools} : {"repoprompt/route":{
          tool:name,invocation_id:"invocation-" + id,context_id:host.badRoute ? alternate : args.context_id,
          workspace_id:target?.workspace.id,window_id:target?.window_id
        }};
        const value = tool(name,args);
        if (host.estimated && name === "workspace_context" && value.file_blocks) {
          const source = value.file_blocks.join("") + (value.code_structure?.content || "");
          meta["repoprompt/source"] = {
            utf8_bytes:new TextEncoder().encode(source).byteLength + (host.mismatch ? 1 : 0),
            estimated_tokens:host.estimated
          };
        }
        if (host.denyCatalog && name === "bind_context") delete meta["repoprompt/tools"];
        if (options.noMeta && !host.reconnected && name === "bind_context") {
          host.reconnected = true;
          delete meta["repoprompt/tools"];
        }
        if (host.hold === name && (!host.holdOp || host.holdOp === (args.op || args.action))) { host.pending = {id,result:reply(value,meta)}; return; }
        host.send({id,result:reply(value,meta)});
      } else if (method === "ui/message" || method === "ui/update-model-context") {
        host.delivered.push({method,params});
        if (host.failSend) throw new Error("Unknown delivery");
        host.send({id,result:{}});
      } else if (method === "ui/request-display-mode") {
        host.send({id,result:params});
      } else if (method === "ui/notifications/size-changed") {
        iframe.height = options.inline ? params.height : Math.min(params.height,options.height || 940);
      } else if (id === "teardown") host.removed = true;
    } catch (error) {
      host.send({id,error:{code:-32603,message:error.message}});
    }
  });
  iframe.srcdoc = html;
}
async function fixture(t,options = {}) {
  const page = await browser.newPage({viewport:{width:options.width || 1040,height:options.height || 980}});
  page.setDefaultTimeout(12000);
  const errors = [];
  page.on("pageerror",e => errors.push(e.message));
  page.on("request",req => errors.push(req.url()));
  await page.setContent('<body style="margin:0"><iframe title="Workspace" style="width:100%;border:0" height="780" sandbox="allow-scripts"></iframe></body>');
  await page.evaluate(serve,{html,selected,alternate,options});
  const frame = page.frameLocator("iframe");
  const el = id => frame.locator("#" + id);
  const get = (action, arg) => page.evaluate(action, arg);
  const click = id => el(id).click();
  const wait = async (id,expected) => {
    await el(id).filter({hasText:expected}).waitFor({state:"visible"});
  };
  const choose = async (count = 3) => {
    await click("startSelection");
    await wait("fileCount",count + " selected files");
  };
  const preview = async () => {
    await el("task").fill("Review error handling and cancellation.");
    await click("prepare");
    await el("preview").waitFor({state:"visible"});
  };
  const shot = async name => {
    if (!process.env.RPCE_PANEL_SCREENSHOTS) return;
    const main = frame.locator("main");
    const height = await main.evaluate(el => el.scrollHeight);
    const previous = await page.locator("iframe").evaluate((iframe,h) => {
      const old = iframe.style.height;
      iframe.style.height = h + "px";
      return old;
    },height);
    await main.screenshot({path:join(process.env.RPCE_PANEL_SCREENSHOTS,name+".png")});
    await page.locator("iframe").evaluate((iframe,h) => iframe.style.height = h,previous);
  };
  t.after(async () => {
    const failures = await get(() => window.fixture.errors);
    await page.close();
    assert.deepEqual(errors,[]);
    assert.deepEqual(failures,[]);
  });
  return {frame,el,get,click,wait,choose,preview,shot,page};
}

test("open is read only and defaults never select the wrong project",async t => {
  const {el,get,choose,shot,click,wait} = await fixture(t);
  await wait("projectTitle","Atlas");
  assert.deepEqual(await get(() => fixture.bootstrap.arguments),{op:"list",_rawJSON:true});
  assert.equal(await el("choices").locator("button").count(),0);
  assert.equal((await get(() => fixture.info)).protocolVersion,"2026-01-26");
  assert.deepEqual(await get(() => fixture.calls),[]);
  await shot("picker");
  await choose();
  assert.equal(await el("tokens").textContent(),"7,884");
  assert.equal((await get(() => fixture.calls))[0].arguments.context_id,selected);
  await shot("desktop");
  await el("task").fill("Atlas only");
  await click("project");
  await el("choices").getByText("Sample",{exact:true}).click();
  await click("startSelection");
  await wait("fileCount","0 selected files");
  assert.equal(await el("task").inputValue(),"");
  await get(() => fixture.windows.pop());
  await click("refresh");
  await wait("notice","previous tab");
  assert.equal(await el("workspace").isVisible(),false);
  assert.equal((await get(() => fixture.calls)).filter(c => c.name === "bind_context").every(c => c.arguments.op === "list"),true);
});
test("an explicit binding requires a deliberate switch and verified discovery before reading",async t => {
  const {el,get,click,wait,shot} = await fixture(t,{bound:true});
  const select = () => el("choices").getByText("Atlas",{exact:true}).click();
  await click("changeProject");
  const button = name => el("routeChange").getByRole("button",{name});
  await select();
  await wait("routeChange","Sample / Review");
  await shot("switch");
  await button("Cancel").click();
  assert.equal(await el("routeChange").isVisible(),false);
  assert.deepEqual(await get(() => fixture.calls),[]);
  await select();
  await button("Switch connection").click();
  await wait("projectTitle","Atlas");
  await click("startSelection");
  await wait("fileCount","3 selected files");
  const calls = await get(() => fixture.calls);
  assert.deepEqual(calls.map(c => c.arguments.op),["list","bind","list","snapshot"]);
  assert.deepEqual(calls[1].arguments,{op:"bind",context_id:selected,_rawJSON:true});
  assert.equal(calls[3].arguments.context_id,selected);
  await click("refresh");
  await wait("fileCount","3 selected files");
  assert.equal((await get(() => fixture.calls)).filter(c => c.arguments.op === "bind").length,1);
});
test("a lost binding reply needs a refresh and cannot repeat the switch",async t => {
  const {el,get,click,wait} = await fixture(t,{bound:true});
  await click("changeProject");
  await el("choices").getByText("Atlas",{exact:true}).click();
  await get(() => { fixture.lostSwitch = true; });
  await el("routeChange").getByText("Switch connection").click();
  await wait("notice","Refresh to verify");
  assert.equal(await el("workspace").isVisible(),false);
  assert.equal(await el("routeChange").isVisible(),false);
  await click("refresh");
  await wait("projectTitle","Atlas");
  await click("startSelection");
  await wait("fileCount","3 selected files");
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.arguments.op),["list","bind","list","snapshot"]);
});
test("a scoped connection never offers a switch to a different tab",async t => {
  const {el,get,click,wait} = await fixture(t,{bound:true,fixed:true});
  await click("changeProject");
  await el("choices").getByText("Atlas",{exact:true}).click();
  await wait("notice","fixed context");
  assert.equal(await el("routeChange").isVisible(),false);
  assert.deepEqual(await get(() => fixture.calls),[]);
});
test("narrow dark panel has no horizontal overflow, and no message action without host support",async t => {
  const {el,choose,preview,shot,frame} = await fixture(t,{width:360,height:844,dark:true,manual:true,structured:true});
  await choose();
  for (const page of ["selection","explore","changes","sessions","selection"]) {
    await frame.locator('[data-page="' + page + '"]').click();
    assert.ok(await frame.locator("body").evaluate(body => body.scrollWidth <= body.clientWidth),page);
  }
  await shot("mobile");
  await preview();
  assert.equal(await el("attach").isVisible(),false);
  assert.equal(await el("send").isVisible(),false);
  assert.equal(await el("copy").isEnabled(),true);
});
test("revalidate source before delivery and exclude the native prompt unless opted in",async t => {
  const {el,get,choose,preview,wait,click,shot} = await fixture(t);
  await choose();
  await preview();
  assert.doesNotMatch(await el("preview").textContent(),/Private CE prompt/);
  assert.match(await el("preview").textContent(),/File: Atlas\/Sources\/Network\/Client.swift/);
  assert.doesNotMatch(await el("preview").textContent(),/\/Users\/ce\//);
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.arguments.include),[
    ["selection","tokens"],["selection","tokens","files","code"]
  ]);
  await get(() => { fixture.body = "Changed after review"; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","Changed after review");
  assert.deepEqual(await get(() => fixture.delivered),[]);
  await shot("review");
  await click("send");
  await wait("notice","accepted the message");
  const messages = await get(() => fixture.delivered);
  assert.equal(messages.length,1);
  assert.equal(messages[0].method,"ui/message");
  assert.match(messages[0].params.content[0].text,/Changed after review/);
  assert.equal(messages[0].params.role,"user");
  assert.equal(await el("review").isVisible(),false);
  await el("includePrompt").check();
  await preview();
  const exact = await el("preview").textContent();
  await click("attach");
  await wait("notice","accepted the attachment");
  const updates = await get(() => fixture.delivered);
  assert.equal(updates[1].params.content[0].text,exact);
  assert.match(exact,/Private CE prompt/);
  assert.equal(updates[1].method,"ui/update-model-context");
});
test("previewing a draft is separate from opting it into a chat",async t => {
  const {el,get,choose,preview,wait,click} = await fixture(t);
  await choose();
  await el("original").locator("summary").click();
  await wait("promptBody","Private CE prompt");
  assert.equal(await el("includePrompt").isChecked(),false);
  await el("maps").locator("summary").click();
  await wait("mapsBody","struct Endpoint");
  await preview();
  assert.doesNotMatch(await el("preview").textContent(),/Private CE prompt/);
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.arguments.include),[
    ["selection","tokens"],["prompt"],["code"],["selection","tokens","files","code"]
  ]);
  await click("closeReview");
  await el("includePrompt").check();
  await get(() => { fixture.emptyPrompt = true; });
  await click("prepare");
  await wait("notice","no CE prompt");
  assert.equal(await el("preview").textContent(),"");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("mismatched routes, missing files, stale counts and omitted maps prevent sharing",async t => {
  const {el,get,choose,wait,click} = await fixture(t);
  await choose();
  await el("task").fill("Check cancellation");
  await el("budget").fill("100");
  await click("prepare");
  await wait("notice","exceeds");
  await el("budget").fill("20000");
  for (const [key,expected] of [["incomplete","bodies"],["omitted","CodeMap"],["noMapCount","CodeMap"],["badRoute","confirm"],["stale","counts"]]) {
    await el("refresh").click();
    await wait("fileCount","3 selected files");
    await el("task").fill("Check cancellation");
    await get(key => { fixture[key] = true; },key);
    await click("prepare");
    await wait("notice",expected);
    assert.equal(await el("review").isVisible(),false);
    if (key === "badRoute") {
      assert.equal(await el("prepare").isDisabled(),true);
      assert.equal(await el("fileList").textContent(),"");
    }
    await get(key => { fixture[key] = false; },key);
  }
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("stale tab totals need a matching native measurement of the actual preview",async t => {
  const {el,get,choose,wait,click} = await fixture(t);
  await get(() => {
    fixture.stale = true;
    fixture.estimated = 201;
    fixture.body = "let 猫 = 12";
    fixture.missing = ["file_tree"];
  });
  await choose();
  await wait("freshness","Cached estimate");
  await el("task").fill("Review this source");
  await el("budget").fill("200");
  await click("prepare");
  await wait("notice","201 estimated tokens");
  await el("budget").fill("250");
  await get(() => { fixture.mismatch = true; });
  await click("prepare");
  await wait("notice","did not match");
  await get(() => { fixture.mismatch = false; fixture.missing = ["files"]; });
  await click("prepare");
  await wait("notice","missing selected content");
  await get(() => { fixture.missing = []; });
  await click("prepare");
  await wait("reviewSummary","201 estimated source tokens");
  await get(() => { fixture.estimated = 270; });
  await click("send");
  await wait("notice","270 estimated tokens");
  assert.deepEqual(await get(() => fixture.delivered),[]);
  await el("budget").fill("300");
  await click("prepare");
  await wait("reviewSummary","270 estimated source tokens");
  await click("send");
  await wait("notice","accepted the message");
  assert.equal((await get(() => fixture.delivered)).length,1);
});

test("index invalidation during a file edit stops delivery until a fresh review",async t => {
  const {el,get,choose,preview,wait,click} = await fixture(t);
  await get(() => {
    fixture.stale = true;
    fixture.estimated = 193;
    fixture.files = fixture.files.filter(file => file.render_mode !== "codemap");
  });
  await choose(2);
  await preview();
  await get(() => {
    fixture.body = "Updated after review";
    fixture.missing = ["codemap_presentation"];
  });
  await click("send");
  await wait("notice","missing selected content");
  assert.match(await el("notice").textContent(),/Nothing was sent/);
  assert.equal(await el("preview").textContent(),"");
  assert.deepEqual(await get(() => fixture.delivered),[]);
  await get(() => { fixture.missing = []; });
  await click("prepare");
  await wait("preview","Updated after review");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("search and read target one root, replace one range and recount the native selection",async t => {
  const {frame,el,get,choose,wait,click,shot} = await fixture(t);
  await choose();
  await click("findFiles");
  await click("treeButton");
  await wait("tree","Parser.swift");
  await el("query").fill("Parser");
  await click("searchButton");
  await wait("searchNote","Results limited");
  await el("searchKind").selectOption("content");
  await el("query").press("Enter");
  await wait("results","<img src=x");
  assert.equal(await frame.locator("img").count(),0);
  await el("results").getByText("<img src=x",{exact:false}).click();
  assert.equal(await el("start").inputValue(),"44");
  await el("end").fill("48");
  await click("read");
  await wait("source","client.read");
  await click("structure");
  await wait("source","ambiguous");
  const structure = await el("source").textContent();
  assert.match(structure,/func parse<T>\(_ input: T\) -> Endpoint/);
  assert.match(structure,/Parser\.swift → Endpoint\.swift · Endpoint/);
  assert.equal(structure.split("Atlas/Sources/Parser.swift").length,2);
  await shot("search");
  await click("addSlice");
  await wait("notice","refreshed");
  await frame.locator('[data-page="selection"]').click();
  await wait("fileList","Lines 44–48");
  await wait("fileCount","4 selected files");
  const calls = await get(() => fixture.calls);
  assert.ok(calls.every(item => item.arguments.context_id === selected && item._meta["repoprompt/ui"]));
  const search = calls.find(item => item.arguments.mode === "content");
  assert.deepEqual(search.arguments.filter.paths,["/Projects/Atlas"]);
  assert.equal(search.arguments.regex,false);
  assert.equal(calls.find(item => item.name === "read_file").arguments.limit,5);
  const edit = calls.find(item => item.name === "manage_selection").arguments;
  assert.equal(edit.op,"set");
  assert.equal(edit.mode,"slices");
  assert.deepEqual(edit.slices,[{path:"/Projects/Atlas/Sources/Parser.swift",ranges:[{start_line:44,end_line:48}]}]);
  assert.equal(calls.at(-1).name,"workspace_context");
});
test("an interrupted native edit requires a recount and is never automatically repeated",async t => {
  const {el,get,choose,wait,click} = await fixture(t);
  await choose();
  await get(() => { fixture.failMutation = true; });
  await el("fileList").getByText("Remove").first().click();
  await wait("notice","Check CE and refresh");
  assert.equal(await el("prepare").isDisabled(),true);
  await click("findFiles");
  assert.equal(await el("addSlice").isDisabled(),true);
  await click("refresh");
  await wait("selectionCount","2");
  assert.equal(await el("explore").isVisible(),true);
  await click("back");
  await wait("fileCount","2 selected files");
  const edits = (await get(() => fixture.calls)).filter(item => item.name === "manage_selection");
  assert.equal(edits.length,1);
  assert.equal(edits[0].arguments.op,"remove");
});
test("git and session views use read-only scoped calls and bounded logs",async t => {
  const {frame,el,get,choose,wait,click,shot} = await fixture(t);
  await choose();
  await frame.locator('[data-page="changes"]').click();
  await wait("diffList","+new");
  await shot("git");
  await frame.locator('[data-page="sessions"]').click();
  await wait("activity","Inspect Client");
  await el("activity").getByText("Read recent log").click();
  await wait("log","Review completed");
  await click("back");
  await click("oracles");
  await wait("activity","Check cancellation");
  await el("activity").getByText("Read recent log").click();
  await wait("log","task handler");
  await click("back");
  await click("workflows");
  await wait("activity","Review code");
  const calls = await get(() => fixture.calls);
  assert.deepEqual(calls.map(item => item.arguments.op),["snapshot","diff","list_sessions","get_log","sessions","read","list_workflows"]);
  assert.equal(calls[1].arguments.artifacts,false);
  assert.equal(calls[1].arguments.repo_root,"/Projects/Atlas");
  assert.equal(calls[3].arguments.limit,5);
  assert.equal(calls[4].arguments.scope,"tab");
  assert.equal(calls[5].arguments.chat_id,"o1");
});
test("missing catalog can be refreshed, disabled tools remain unavailable",async t => {
  const {el,get,choose,wait,click} = await fixture(t,{noMeta:true,disabled:"manage_selection"});
  await wait("notice","tool permissions");
  assert.equal(await el("retry").isVisible(),true);
  await click("refresh");
  await choose();
  assert.equal(await el("fileList").getByText("Remove").first().isDisabled(),true);
  await click("findFiles");
  assert.equal(await el("addMap").isDisabled(),true);
  assert.equal((await get(() => fixture.calls)).some(item => item.name === "manage_selection"),false);
});
test("tool changes invalidate previews, and discovery refreshes access without a host tools/list proxy",async t => {
  const {el,get,choose,preview,wait,click} = await fixture(t);
  await choose();
  await preview();
  await get(() => {
    fixture.tools = fixture.tools.filter(name => name !== "manage_selection");
    fixture.send({method:"notifications/tools/list_changed"});
  });
  await wait("notice","access changed");
  assert.equal(await el("preview").textContent(),"");
  assert.equal(await el("send").isDisabled(),true);
  await click("refresh");
  await wait("fileCount","3 selected files");
  assert.equal(await el("fileList").getByText("Remove").first().isDisabled(),true);
  assert.equal(await el("task").inputValue(),"Review error handling and cancellation.");
  await get(() => fixture.tools.push("manage_selection"));
  await click("refresh");
  await wait("fileCount","3 selected files");
  assert.equal(await el("fileList").getByText("Remove").first().isEnabled(),true);
  assert.equal((await get(() => fixture.events)).includes("tools/list"),false);
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("a disabled context snapshot still allows path exploration without selection writes",async t => {
  const {el,wait,click,get} = await fixture(t,{disabled:"workspace_context"});
  await click("startSelection");
  await wait("notice","workspace_context");
  await click("findFiles");
  await el("query").fill("Parser");
  await click("searchButton");
  await wait("results","Parser.swift");
  assert.equal(await el("results").getByText("Add file").isDisabled(),true);
  await el("searchKind").selectOption("content");
  assert.equal(await el("searchButton").isDisabled(),true);
  assert.deepEqual((await get(() => fixture.calls)).map(call => call.name),["file_search"]);
});
test("an uncertain handoff cannot be resent, teardown drops source and acknowledges the host",async t => {
  const {el,get,choose,preview,wait,click,page} = await fixture(t);
  await choose();
  await preview();
  await get(() => { fixture.failSend = true; });
  await click("send");
  await wait("notice","No automatic retry");
  assert.equal(await el("send").isDisabled(),true);
  assert.equal(await el("attach").isDisabled(),true);
  assert.equal((await get(() => fixture.delivered)).length,1);
  await get(() => fixture.send({id:"teardown",method:"ui/resource-teardown",params:{}}));
  await page.waitForFunction(() => window.fixture.removed);
  await wait("connection","Disconnected");
  assert.equal(await el("preview").textContent(),"");
  assert.equal(await el("task").inputValue(),"");
  assert.equal(await el("fileList").textContent(),"");
  for (const id of ["projectName","projectTitle","tabLabel","treeRoot","gitRoot","choices","routeChange","toolNames"]) {
    assert.equal(await el(id).textContent(),"",id);
  }
});
test("a large payload fails closed and never falls back to filenames or a truncated message",async t => {
  const {el,get,choose,click,wait} = await fixture(t);
  await choose();
  await el("task").fill("Explain the implementation");
  await get(() => { fixture.body = "日".repeat(100000); });
  await click("prepare");
  await wait("notice","256 KiB");
  assert.equal(await el("preview").textContent(),"");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("a restored sidebar with 1,676 tabs shows a single project and can search inactive sessions",async t => {
  const {el,get,click,wait,shot,frame} = await fixture(t,{tabCount:1676,restored:true,dark:true,width:1376,height:740});
  await wait("projectTitle","Atlas");
  assert.equal(await el("tabLabel").textContent(),"API migration");
  assert.ok(await frame.locator("button:visible").count() <= 11);
  assert.doesNotMatch(await frame.locator("main").innerText(),/Background session|enabled tools|1,676/);
  assert.deepEqual(await get(() => fixture.calls),[]);
  const boot = await get(() => fixture.bootstrap);
  assert.equal(boot.name,"bind_context");
  assert.deepEqual(boot.arguments,{op:"list",_rawJSON:true});
  await shot("home-dark");
  await click("changeProject");
  await wait("pickerHint","2 projects");
  assert.equal(await el("choices").locator(".choice").count(),2);
  await el("choices").getByText("1,676 tabs").click();
  assert.equal(await el("choices").locator(".choice").count(),10);
  await wait("pickerHint","1–10 of 1,676 tabs");
  await shot("tabs");
  await click("back");
  await wait("pickerTitle","Choose a project");
  await click("back");
  await wait("projectTitle","Atlas");
  await click("switchTab");
  await el("filter").fill("session 1372");
  await wait("pickerHint","1 tab");
  await el("choices").getByText("Background session 1372",{exact:true}).click();
  await wait("tabLabel","Background session 1372");
  assert.deepEqual(await get(() => fixture.calls),[]);
  await click("startSelection");
  await wait("fileCount","3 selected files");
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.arguments.context_id),["session-1372"]);
});
test("Home can return through tabs and projects without changing CE or losing drafts",async t => {
  const {el,click,get,choose,wait,frame,shot} = await fixture(t,{width:335,tabCount:12,dark:true});
  await wait("projectTitle","Atlas");
  assert.equal(await el("back").isVisible(),false);
  await choose();
  await el("task").fill("Check the first tab");
  await click("home");
  await click("switchTab");
  await el("filter").fill("Background session");
  await click("nextProjects");
  await wait("pickerHint","11–11 of 11 tabs");
  assert.equal(await el("nextProjects").isDisabled(),true);
  await el("filter").press("Enter");
  assert.equal(await el("picker").isVisible(),true,"one row on the last page is not one search match");
  await el("choices").locator(".choiceMain").click();
  await wait("tabLabel","Background session 1");
  assert.equal(await el("back").isVisible(),true);
  assert.ok(await frame.locator("body").evaluate(body => body.scrollWidth <= body.clientWidth));
  await shot("return-tab");
  await click("changeProject");
  await el("choices").getByText("Sample",{exact:true}).click();
  await wait("projectTitle","Sample");
  await click("back");
  await wait("tabLabel","Background session 1");
  await el("changeProject").press("Escape");
  await wait("tabLabel","API migration");
  assert.equal(await el("back").isVisible(),false);
  assert.deepEqual((await get(() => fixture.calls)).map(call => call.arguments.op),["snapshot","list","list"]);
  await choose();
  assert.equal(await el("task").inputValue(),"Check the first tab");
});

test("Back after a binding change requires fresh consent and verifies the return route",async t => {
  const {el,get,click,wait} = await fixture(t,{bound:true});
  await click("changeProject");
  await el("choices").getByText("Atlas",{exact:true}).click();
  const confirm = () => el("routeChange").getByText("Switch connection").click();
  const binds = () => get(() => fixture.calls.filter(c => c.arguments.op === "bind").map(c => c.arguments.context_id));
  await confirm();
  await wait("projectTitle","Atlas");
  await click("back");
  await wait("routeChange","Switch to Sample / Review");
  await el("routeChange").getByText("Cancel").click();
  await click("home");
  await wait("projectTitle","Atlas");
  assert.deepEqual(await binds(),[selected]);
  await click("back");
  await confirm();
  await wait("projectTitle","Sample");
  assert.deepEqual(await binds(),[selected,alternate]);
  assert.equal(await el("back").isVisible(),false);
  await click("startSelection");
  await wait("fileCount","0 selected files");
  assert.equal(await get(() => fixture.calls.at(-1).arguments.context_id),alternate);
});

test("Back skips a closed destination without guessing a replacement or reopening a window",async t => {
  const {el,get,click,wait} = await fixture(t,{saved:true});
  await click("changeProject");
  await el("choices").getByText("Sample",{exact:true}).click();
  await wait("projectTitle","Sample");
  await get(() => fixture.windows.shift());
  await click("back");
  await wait("notice","previous tab is unavailable");
  await wait("pickerTitle","Choose a project");
  await click("home");
  await wait("projectTitle","Sample");
  assert.deepEqual(await get(() => fixture.calls.map(c => c.arguments.op)),["list"]);
  assert.equal(await el("back").isVisible(),false);
});

test("Home cancels a slow return and keeps the current project when the old discovery arrives",async t => {
  const {el,get,click,wait,page} = await fixture(t);
  await click("changeProject");
  await el("choices").getByText("Sample",{exact:true}).click();
  await wait("projectTitle","Sample");
  await get(() => { fixture.hold = "bind_context"; });
  await click("back");
  await page.waitForFunction(() => !!fixture.pending);
  await click("home");
  await wait("projectTitle","Sample");
  await get(() => { fixture.hold = null; fixture.send(fixture.pending); });
  await click("startSelection");
  await wait("fileCount","0 selected files");
  assert.equal(await get(() => fixture.calls.at(-1).arguments.context_id),alternate);
  await click("home");
  await click("back");
  await wait("projectTitle","Atlas");
});

test("the tab picker disambiguates identical names and filters by context ID",async t => {
  const {el,click,get,wait} = await fixture(t,{tabCount:2});
  await get(() => { fixture.windows[0].tabs[0].name = "API migration"; });
  await click("refresh");
  await click("switchTab");
  await wait("choices","AAAA0000");
  assert.equal(await el("choices").locator(".choice").count(),2);
  await el("filter").fill("aaaa0000");
  await wait("pickerHint","1 tab");
  assert.equal(await el("choices").locator(".choice").count(),1);
  await el("filter").press("Enter");
  await wait("projectTitle","Atlas");
});

test("ambiguous projects need a choice, empty windows have a useful refresh path",async t => {
  const {el,wait,get,click} = await fixture(t,{noActive:true,tabCount:5});
  await wait("pickerHint","2 projects");
  await el("choices").getByText("Atlas",{exact:true}).click();
  await wait("pickerHint","5 tabs");
  await click("back");
  await wait("pickerHint","2 projects");
  await el("filter").fill("bad input");
  await wait("pickerHint","No matches");
  await el("choices").getByText("Clear search").click();
  await wait("pickerHint","2 projects");
  assert.deepEqual(await get(() => fixture.calls),[]);
  await get(() => { fixture.windows.length = 0; });
  await click("refresh");
  await wait("pickerHint","enable MCP");
  assert.equal(await el("refresh").isEnabled(),true);
  assert.equal(await el("startSelection").isVisible(),false);
});
test("search, inspect, preview, return to the same results and keep drafts per target",async t => {
  const {el,click,wait,get,frame,choose,shot} = await fixture(t,{dark:true,width:356,height:756});
  await wait("projectTitle","Atlas");
  await shot("home-mobile");
  await el("quickQuery").fill("Parser");
  await el("quickQuery").press("Enter");
  await wait("results","Parser.swift");
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.name),["file_search"]);
  await el("results").getByText("Inspect").click();
  await click("read");
  await wait("source","client.read()");
  await click("nextLines");
  await wait("readHint","81–160");
  await click("prevLines");
  await wait("readHint","1–80");
  await click("askSource");
  await wait("preview","Parser.swift");
  await el("reviewTask").fill("Explain only these lines.");
  await wait("preview","Explain only");
  assert.doesNotMatch(await el("preview").textContent(),/Private CE prompt|Endpoint.swift/);
  assert.equal(await el("back").isVisible(),true);
  await click("back");
  assert.equal(await el("source").isVisible(),true);
  await click("askSource");
  await wait("preview","Explain only these lines.");
  await click("back");
  await el("filePath").press("Escape");
  await wait("results","Parser.swift");
  assert.equal(await el("query").inputValue(),"Parser");
  await click("home");
  assert.equal(await el("quickQuery").inputValue(),"Parser");
  await choose();
  await el("task").fill("Draft for Atlas");
  await click("home");
  await click("changeProject");
  await el("choices").getByText("Sample",{exact:true}).click();
  await click("startSelection");
  await wait("fileCount","0 selected files");
  assert.equal(await el("task").inputValue(),"");
  assert.equal(await el("source").textContent(),"");
  await click("project");
  await el("choices").getByText("Atlas",{exact:true}).click();
  await choose();
  assert.equal(await el("task").inputValue(),"Draft for Atlas");
  assert.ok(await frame.locator("body").evaluate(body => body.scrollWidth <= body.clientWidth));
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("Back remains usable while a slow read is pending, late replies cannot move the panel",async t => {
  const {el,click,wait,get,page} = await fixture(t);
  await wait("projectTitle","Atlas");
  await get(() => { fixture.hold = "file_search"; });
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await page.waitForFunction(() => !!window.fixture.pending);
  assert.equal(await el("back").isEnabled(),true);
  await click("back");
  await wait("projectTitle","Atlas");
  await get(() => { fixture.send(fixture.pending); });
  await click("startSelection");
  await wait("fileCount","3 selected files");
  assert.equal(await el("results").textContent(),"");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("diff review is scoped to checked files, rechecks the patch, and never writes selection",async t => {
  const {el,get,click,wait,shot} = await fixture(t,{multipleFiles:true,dark:true});
  await click("startChanges");
  await wait("diffList","+new");
  await el("compare").selectOption("staged");
  await wait("diffList","+new");
  await el("diffList").getByLabel("Include Tests/OldTests.swift").uncheck();
  await shot("changes");
  await click("askPatch");
  await wait("preview","+new");
  await el("reviewTask").fill("Is cancellation propagated?");
  const original = await el("preview").textContent();
  assert.match(original,/Is cancellation propagated\?/);
  assert.doesNotMatch(original,/deleted test|OldTests.swift/);
  await shot("diff-preview");
  await get(() => { fixture.patch = "-old\n+updated line"; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","+updated line");
  const exact = await el("preview").textContent();
  assert.deepEqual(await get(() => fixture.delivered),[]);
  await click("attach");
  await wait("notice","accepted the attachment");
  assert.equal(await el("diffList").isVisible(),true);
  const delivered = await get(() => fixture.delivered);
  assert.equal(delivered.length,1);
  assert.equal(delivered[0].params.content[0].text,exact);
  const calls = await get(() => fixture.calls);
  assert.ok(calls.every(item => item.name === "git" && !item.arguments.artifacts && item.arguments.context_id === selected));
  assert.equal(calls.filter(item => item.arguments.detail === "full").length,3);
  for (const call of calls.slice(-3)) {
    assert.equal(call.arguments.compare,"staged");
    assert.deepEqual(call.arguments.paths,["Sources/Client.swift"]);
  }
});
test("an incomplete diff starts with no files checked and partial output cannot be sent",async t => {
  const {el,get,click,wait} = await fixture(t,{multipleFiles:true,largeDiff:true});
  await click("startChanges");
  await wait("diffNote","Large diff");
  assert.equal(await el("askPatch").isDisabled(),true);
  await el("diffList").getByLabel("Include Sources/Client.swift").check();
  await get(() => { fixture.incompletePatch = true; });
  await click("askPatch");
  await wait("notice","truncated");
  assert.equal(await el("preview").textContent(),"");
  await get(() => { fixture.incompletePatch = false; });
  await click("askPatch");
  await wait("preview","+new");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("an excerpt or session is reviewed independently of selection and revalidated on send",async t => {
  const {el,get,click,wait,shot} = await fixture(t);
  await click("startSessions");
  await wait("activity","Inspect Client");
  await el("activity").getByText("Read recent log").click();
  await wait("log","Review completed");
  await click("askLog");
  await wait("preview","Review completed");
  await shot("log-preview");
  await get(() => { fixture.transcript = "new information"; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","new information");
  await click("send");
  await wait("notice","accepted the message");
  await click("home");
  assert.ok((await get(() => fixture.calls)).every(c => c.name === "agent_manage"));
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await wait("results","Parser.swift");
  await el("results").getByText("Inspect").click();
  await click("read");
  await wait("source","client.read");
  await click("askSource");
  await wait("preview","client.read");
  await get(() => { fixture.body = "changed code"; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","changed code");
  await click("send");
  await wait("notice","accepted the message");
  const sent = await get(() => fixture.delivered);
  assert.equal(sent.length,2);
  assert.match(sent[0].params.content[0].text,/new information/);
  assert.match(sent[1].params.content[0].text,/changed code/);
  assert.doesNotMatch(sent[1].params.content[0].text,/new information|Endpoint.swift/);
});
test("the selected root is required for multi-repo search and git review",async t => {
  const {el,get,click,wait} = await fixture(t,{multiRoot:true});
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await wait("notice","Select a repository");
  assert.deepEqual(await get(() => fixture.calls),[]);
  await el("quickRoot").selectOption("/Projects/Lib");
  await click("quickSearch");
  await wait("results","Parser.swift");
  assert.deepEqual((await get(() => fixture.calls))[0].arguments.filter.paths,["/Projects/Lib"]);
  await click("home");
  await click("startChanges");
  await wait("diffNote","Choose a repository");
  assert.equal((await get(() => fixture.calls)).length,1);
  await el("gitRoot").selectOption("/Projects/Lib");
  await wait("diffList","+new");
  assert.equal((await get(() => fixture.calls)).at(-1).arguments.repo_root,"/Projects/Lib");
});

test("Browse exposes actionable indexed paths with a controlled search size",async t => {
  const {el,get,click,wait} = await fixture(t);
  await click("browse");
  await wait("results","Parser.swift");
  await click("moreResults");
  await wait("results","Parser.swift");
  await el("results").getByText("Inspect").click();
  assert.match(await el("filePath").inputValue(),/Parser.swift$/);
  await click("back");
  await wait("results","Parser.swift");
  const calls = await get(() => fixture.calls);
  assert.deepEqual(calls.map(c => [c.name,c.arguments.mode,c.arguments.max_results]),
    [["file_search","path",20],["file_search","path",40]]);
  assert.ok(calls.every(c => c.arguments.regex && c.arguments.filter.paths.length === 1));
  await el("query").fill("client");
  assert.equal(await el("moreResults").isVisible(),false);
});
test("filtering and ranking a large selection never silently change the reviewed context",async t => {
  const {el,get,click,wait,choose,frame} = await fixture(t);
  await get(() => {
    fixture.files = Array.from({length:54},(_,i) => ({path:"Atlas/File-"+i+".swift",render_mode:"full",tokens:i+10}));
  });
  await choose(54);
  assert.equal(await el("fileList").locator(".file").count(),20);
  await click("moreFiles");
  assert.equal(await el("fileList").locator(".file").count(),40);
  await el("sortSelection").selectOption("largest");
  assert.equal(await el("fileList").locator(".filename").first().textContent(),"File-53.swift");
  await el("selectionFilter").fill("File-37.");
  assert.equal(await el("fileList").locator(".file").count(),1);
  await wait("filterNote","entire CE selection");
  await frame.getByText("Find test gaps",{exact:true}).click();
  await click("prepare");
  await wait("reviewSummary","54 files");
  await wait("preview","File-0.swift");
  await wait("preview","File-53.swift");
  assert.ok((await get(() => fixture.calls)).every(c => c.name === "workspace_context"));
  assert.deepEqual(await get(() => fixture.delivered),[]);
});
test("refresh failure has a way home, retains drafts and never labels the connection live",async t => {
  const {el,get,click,wait,choose,shot} = await fixture(t,{dark:true});
  await choose();
  await el("task").fill("Keep this draft");
  await get(() => { fixture.denyCatalog = true; });
  await click("refresh");
  await wait("offline","Reconnect");
  assert.equal(await el("connection").textContent(),"Offline");
  assert.equal(await el("capabilities").textContent(),"");
  await shot("offline");
  await click("offlineHome");
  await wait("projectTitle","Atlas");
  assert.equal(await el("startSelection").isEnabled(),false);
  await get(() => { fixture.denyCatalog = false; });
  await click("resume");
  await wait("connection","Connected");
  await choose();
  assert.equal(await el("task").inputValue(),"Keep this draft");
  assert.ok((await get(() => fixture.calls)).every(c => ["list","snapshot"].includes(c.arguments.op)));
});

test("a preloaded opener can deliver the project index privately without a second discovery",async t => {
  const {el,wait,choose,get} = await fixture(t,{earlyOpener:true,restored:true,tabCount:1676});
  await wait("projectTitle","Atlas");
  assert.equal(await get(() => fixture.bootstrap),null);
  assert.deepEqual(await get(() => fixture.calls),[]);
  assert.equal(await el("choices").textContent(),"");
  await choose();
  assert.deepEqual((await get(() => fixture.calls)).map(c => c.name),["workspace_context"]);
});

test("long sessions open at the end, page without overlap and verify only the chosen excerpt",async t => {
  const {el,get,click,wait,shot} = await fixture(t,{turns:12,sessionCount:17});
  await click("startSessions");
  await wait("activity","Inspect Client");
  assert.equal(await el("activity").locator(".file").count(),15);
  await el("sessionFilter").fill("Session 17");
  await wait("sessionMatches","0 of 15");
  await click("moreSessions");
  await wait("sessionMatches","1 of 17");
  await el("sessionFilter").fill("test-model");
  await wait("activity","Inspect Client");
  await el("activity").getByText("Read recent log").filter({visible:true}).click();
  await wait("logNote","Turns 8–12 of 12");
  await wait("log","Turn 12");
  assert.doesNotMatch(await el("log").textContent(),/Turn 7/);
  assert.equal(await el("log").locator("img").count(),0);
  assert.equal(await el("newerTurns").isDisabled(),true);
  await shot("session");
  await click("olderTurns");
  await wait("logNote","Turns 3–7 of 12");
  await click("olderTurns");
  await wait("logNote","Turns 1–2 of 12");
  assert.equal(await el("olderTurns").isDisabled(),true);
  await click("askLog");
  await wait("preview","<user>Turn 2</user>");
  await click("attach");
  await wait("notice","attachment");
  assert.deepEqual(await get(() => fixture.calls.filter(c => c.arguments.op === "get_log").map(c => [c.arguments.offset,c.arguments.limit])),
    [[0,5],[7,5],[2,5],[0,2],[0,2]]);
  await click("newerTurns");
  await wait("logNote","Turns 3–7 of 12");
  await click("latestTurns");
  await wait("logNote","Turns 8–12 of 12");
  await click("askLog");
  await wait("preview","Turn 12");
  await get(() => { fixture.turns = 13; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","Turn 13");
  assert.equal((await get(() => fixture.delivered)).length,1);
  await click("back");
  await wait("logNote","Turns 9–13 of 13");
  await click("back");
  assert.equal(await el("sessionFilter").inputValue(),"test-model");
  await click("home");
  await el("startSessions").waitFor({state:"visible"});
});
test("Oracle log from the wrong tab stays out of preview",async t => {
  const {el,get,click,wait} = await fixture(t,{wrongChat:true});
  await click("startSessions");
  await click("oracles");
  await wait("activity","Check cancellation");
  await el("activity").getByText("Read recent log").click();
  await wait("notice","another session or tab");
  assert.equal(await el("transcript").isVisible(),false);
  assert.equal(await el("log").textContent(),"");
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("Back dismisses a pending picker refresh without reopening the picker or losing the project filter",async t => {
  const {el,click,wait,get,page} = await fixture(t,{tabCount:31});
  await click("changeProject");
  await el("filter").fill("atlas");
  await el("choices").getByText("31 tabs").click();
  await wait("pickerHint","31 tabs");
  await el("filter").fill("Background");
  await click("back");
  assert.equal(await el("filter").inputValue(),"atlas");
  await wait("pickerHint","1 project");
  await get(() => { fixture.hold = "bind_context"; });
  await click("refresh");
  await page.waitForFunction(() => !!window.fixture.pending);
  await click("back");
  await wait("projectTitle","Atlas");
  await get(() => { fixture.send(fixture.pending); });
  await click("startSelection");
  await wait("fileCount","3 selected files");
  assert.equal(await el("picker").isVisible(),false);
});
test("leaving during a switch preflight prevents binding, leaving after submit never repeats a bind",async t => {
  for (const op of ["list","bind"]) {
    const {el,get,click,wait,page} = await fixture(t,{bound:true});
    await click("changeProject");
    await el("choices").getByText("Atlas",{exact:true}).click();
    await get(held => { fixture.hold = "bind_context"; fixture.holdOp = held; },op);
    await el("routeChange").getByText("Switch connection").click();
    await page.waitForFunction(() => !!window.fixture.pending);
    await click("home");
    await wait("projectTitle","Sample");
    if (op === "bind") assert.equal(await el("startSelection").isEnabled(),false);
    await get(() => { fixture.hold = null; fixture.send(fixture.pending); });
    await wait("projectTitle",op === "bind" ? "Atlas" : "Sample");
    await click("startSelection");
    await el("selection").waitFor({state:"visible"});
    const ops = await get(() => fixture.calls.filter(c => c.name === "bind_context").map(c => c.arguments.op));
    assert.deepEqual(ops,op === "bind" ? ["list","bind","list"] : ["list"]);
  }
});

test("large diffs are paged, start unchecked and review exactly the checked paths across filters",async t => {
  const {el,get,click,wait,shot} = await fixture(t,{diffExtra:26,dark:true});
  await click("startChanges");
  await wait("diffRange","1–12 of 27");
  assert.equal(await el("askPatch").isDisabled(),true);
  assert.equal(await el("diffList").locator(".file").count(),12);
  await el("diffList").getByLabel("Include Sources/Client.swift").check();
  await click("nextDiff");
  await wait("diffRange","13–24 of 27");
  await wait("diffRange","1 outside this page");
  await el("diffList").getByLabel("Include New/Task15.swift").check();
  await el("diffFilter").fill("Task26");
  await wait("diffRange","2 outside this page");
  await click("toggleDiff");
  await wait("diffRange","3 checked");
  await shot("filtered-changes");
  await click("askPatch");
  await wait("preview","+after 26");
  const message = await el("preview").textContent();
  assert.match(message,/Client\.swift/);
  assert.match(message,/Task15\.swift/);
  assert.doesNotMatch(message,/Task16\.swift/);
  assert.deepEqual(await get(() => fixture.calls.at(-1).arguments.paths),["Sources/Client.swift","New/Task15.swift","New/Task26.swift"]);
  await click("back");
  assert.equal(await el("diffFilter").inputValue(),"Task26");
  await click("clearDiff");
  assert.equal(await el("askPatch").isDisabled(),true);
  await el("diffFilter").fill("");
  await click("nextDiff");
  await click("nextDiff");
  await wait("diffRange","25–27 of 27");
  await click("toggleDiff");
  await click("prevDiff");
  await wait("diffRange","3 outside this page");
  await click("refresh");
  await wait("diffRange","13–24 of 27");
  await wait("diffRange","3 outside this page");
  await el("compare").selectOption("staged");
  await wait("diffRange","1–12 of 27");
  assert.equal(await el("askPatch").isDisabled(),true);
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("refresh stays in the reader and follows log pages, while source reads remain explicit",async t => {
  const {el,click,wait,get} = await fixture(t,{turns:19,sessionCount:18});
  await click("startSessions");
  await wait("activity","Inspect Client");
  await el("sessionFilter").fill("test-model");
  await el("activity").locator(".file:visible").getByText("Read recent log").click();
  await wait("logNote","Turns 15–19");
  await get(() => { fixture.turns = 22; });
  await click("refresh");
  await wait("logNote","Turns 18–22");
  await click("olderTurns");
  await wait("logNote","Turns 13–17");
  await get(() => { fixture.turns = 23; });
  await click("refresh");
  await wait("logNote","Turns 13–17 of 23");
  await click("back");
  await click("refresh");
  await wait("sessionMatches","1 of 15");
  assert.equal(await el("sessionFilter").inputValue(),"test-model");
  await click("home");
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await wait("results","Parser.swift");
  await el("results").getByText("Inspect").click();
  await click("read");
  await wait("source","client.read");
  const path = await el("filePath").inputValue();
  await click("refresh");
  await wait("notice","reload this file");
  assert.equal(await el("inspector").isVisible(),true);
  assert.equal(await el("filePath").inputValue(),path);
  assert.equal(await el("source").textContent(),"");
  assert.equal((await get(() => fixture.calls.filter(c => c.name === "read_file"))).length,1);
  await click("back");
  await wait("results","Parser.swift");
});
test("permission changes without a host notification discard old content and preserve only the local draft",async t => {
  const {el,get,choose,click,wait,frame} = await fixture(t);
  await choose();
  await el("task").fill("Find regressions in retry handling.");
  await frame.locator('[data-page="changes"]').click();
  await wait("diffList","+new");
  await get(() => { fixture.tools = fixture.tools.filter(tool => tool !== "git"); });
  await click("refresh");
  await wait("notice","tool access changed");
  assert.equal(await el("startChanges").isDisabled(),true);
  assert.equal(await el("diffList").textContent(),"");
  assert.equal(await el("back").isVisible(),false);
  await choose();
  assert.equal(await el("task").inputValue(),"Find regressions in retry handling.");
  assert.equal((await get(() => fixture.calls)).filter(c => c.name === "git").length,1);
});

test("an inline host can size to a long diff without losing Back or Home",async t => {
  const {el,page,click,wait,get} = await fixture(t,{diffExtra:26,inline:true,maxHeight:520,height:740});
  await click("startChanges");
  await wait("diffRange","1–12 of 27");
  const last = el("diffList").locator(".file").last();
  await last.scrollIntoViewIfNeeded();
  const dimensions = await last.evaluate(row => ({
    top:document.getElementById("back").getBoundingClientRect().top,
    height:innerHeight,scroll:scrollY,bottom:row.getBoundingClientRect().bottom
  }));
  assert.ok(dimensions.scroll > 0 && dimensions.height <= 520);
  assert.ok(dimensions.top >= 0 && dimensions.top < 60 && dimensions.bottom <= dimensions.height + 1);
  assert.equal(await get(() => scrollY),0);
  await get(() => fixture.send({method:"ui/notifications/host-context-changed",
    params:{containerDimensions:{maxHeight:420}}}));
  await page.waitForFunction(() => document.querySelector("iframe").height === "420");
  await click("back");
  await wait("landing","Review changes");
  await click("startChanges");
  await last.scrollIntoViewIfNeeded();
  await click("home");
  await wait("landing","Review changes");
});

test("the fixed header cannot cover a focused control in a long diff or under a notice",async t => {
  const {el,click,wait,choose} = await fixture(t,{width:320,height:440,diffExtra:20});
  const reveal = async target => {
    await target.focus();
    assert.ok(await target.evaluate(control => {
      control.scrollIntoView({block:"start"});
      const rect = control.getBoundingClientRect();
      const header = document.querySelector("header").getBoundingClientRect();
      return control === document.activeElement && rect.top >= header.bottom && rect.bottom <= innerHeight;
    }),"The full control should remain visible below the header");
  };
  await click("startChanges");
  await wait("diffRange","1–12 of 21");
  await reveal(el("diffList").locator("input[type=checkbox]").nth(5));
  await click("home");
  await choose();
  await click("prepare");
  await wait("notice","Add a task");
  await reveal(el("budget"));
});

test("visible project and connection names are announced and source can receive keyboard focus",async t => {
  const {el,frame,get,click,wait} = await fixture(t,{width:320,height:568,dark:true});
  await wait("projectTitle","Atlas");
  assert.equal(await frame.getByRole("heading",{level:1,name:/Atlas/}).count(),1);
  const named = name => frame.getByRole("button",{name}).count();
  assert.equal(await named(/Atlas.*Switch project/),1);
  assert.ok(await el("projectTitle").evaluate(box => box.scrollWidth <= box.clientWidth),
    "A short project name should fit even on a narrow panel");
  assert.equal(await named(/Connected.*Connection details/),1);
  assert.equal(await named(/API migration.*Change CE tab/),1);
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await el("results").getByText("Inspect").click();
  assert.equal(await named(/Atlas.*Switch project or tab/),1);
  await get(() => { fixture.body = "let result = client.longRunningRequest()\n".repeat(80); });
  await click("read");
  await wait("source","longRunningRequest");
  await el("structure").press("Tab");
  assert.equal(await el("source").evaluate(box =>
    box === document.activeElement && box.scrollHeight > box.clientHeight),true);
  await el("source").press("Escape");
  await wait("results","Parser.swift");
  assert.equal(await frame.locator("body").evaluate(b => b.scrollWidth <= b.clientWidth),true);
});

test("word navigation stays in the draft and keyboard Back returns to the project",async t => {
  const {el,wait,choose} = await fixture(t);
  await choose();
  await el("task").fill("Review this implementation");
  await el("task").press("Alt+ArrowLeft");
  assert.equal(await el("task").isVisible(),true);
  assert.equal(await el("task").inputValue(),"Review this implementation");
  await el("task").press("Meta+[");
  await wait("landing","Build context");
  await choose();
  assert.equal(await el("task").inputValue(),"Review this implementation");
  await el("back").press("Alt+ArrowLeft");
  await wait("landing","Build context");
});

test("the keyboard can choose one matching tab without opening an ambiguous result",async t => {
  const {el,wait,click,get} = await fixture(t,{tabCount:30});
  await click("switchTab");
  await el("filter").fill("Background session 2");
  await el("filter").press("Enter");
  assert.equal(await el("picker").isVisible(),true);
  await el("filter").fill("Background session 25");
  await el("filter").press("Enter");
  await wait("tabLabel","Background session 25");
  assert.deepEqual(await get(() => fixture.calls),[]);
});

test("index activity alone cannot trap an unchanged code outline in review",async t => {
  const {el,click,get,wait} = await fixture(t);
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await el("results").getByText("Inspect").click();
  await click("structure");
  await wait("source","func parse");
  await click("askSource");
  const preview = await el("preview").textContent();
  await get(() => { fixture.indexReady = true; });
  await click("attach");
  await wait("notice",/accepted|changed/);
  assert.deepEqual(await get(() => fixture.delivered),[{
    method:"ui/update-model-context",params:{content:[{type:"text",text:preview}]}
  }]);
  assert.match(preview,/may be incomplete/);
  await click("askSource");
  await get(() => { fixture.indexReady = false; fixture.changedSymbols = true; });
  await click("send");
  await wait("notice","Nothing was sent");
  await wait("preview","Parser.swift → Endpoint.swift · NewEndpoint");
  assert.equal((await get(() => fixture.delivered)).length,1);
});

test("an unavailable graph is never offered as code and losing it blocks a pending handoff",async t => {
  const {el,click,get,wait} = await fixture(t);
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await el("results").getByText("Inspect").click();
  await get(() => { fixture.stoppedIndex = true; });
  await click("structure");
  await wait("notice","Retry Code Map Indexing");
  assert.equal(await el("askSource").isVisible(),false);
  assert.equal(await el("source").textContent(),"");
  assert.equal(await el("read").isEnabled(),true);
  await click("read");
  await wait("source","client.read()");
  await get(() => { fixture.stoppedIndex = false; });
  await click("structure");
  await wait("source","func parse");
  await click("askSource");
  await wait("preview","func parse");
  await get(() => { fixture.stoppedIndex = true; });
  await click("attach");
  await wait("notice","Nothing was sent");
  assert.equal(await el("review").isVisible(),false);
  assert.equal(await el("askSource").isVisible(),false);
  assert.equal(await el("read").isEnabled(),true);
  assert.deepEqual(await get(() => fixture.delivered),[]);
});

test("a CodeMap must render before it replaces a file or gets added to the native selection",async t => {
  const {el,get,choose,wait} = await fixture(t);
  await choose();
  const entry = el("fileList").locator(".file").filter({hasText:"/Client.swift"});
  const edits = async () => get(() => fixture.calls.filter(c => c.name === "manage_selection").map(c => c.arguments.op));
  await get(() => { fixture.mapNotReady = true; });
  await entry.getByText("Use CodeMap").click();
  await wait("notice","Selection unchanged");
  await entry.locator(".badge.full").waitFor();
  assert.deepEqual(await edits(),["preview"]);
  await get(() => { fixture.mapNotReady = false; });
  await entry.getByText("Use CodeMap").click();
  await entry.locator(".badge.codemap").waitFor();
  await entry.getByText("Use full file").click();
  await entry.locator(".badge.full").waitFor();
  await wait("fileCount","3 selected files");
  assert.deepEqual(await edits(),["preview","preview","demote","promote"]);
  await get(() => { fixture.mapNotReady = true; });
  await entry.getByText("Inspect").click();
  await el("addMap").click();
  await wait("notice","Selection unchanged");
  assert.deepEqual(await edits(),["preview","preview","demote","promote","preview"]);
});

test("Back during a CodeMap check cancels the proposed write even if the map is ready",async t => {
  const {el,get,choose,click,wait,page} = await fixture(t);
  await choose();
  await get(() => { fixture.hold = "manage_selection"; fixture.holdOp = "preview"; });
  await el("fileList").getByText("Use CodeMap").first().click();
  await page.waitForFunction(() => !!fixture.pending);
  await click("back");
  await wait("landing","Build context");
  await get(() => { fixture.hold = null; fixture.send(fixture.pending); });
  await choose();
  await el("fileList").locator(".badge.full").waitFor();
  assert.deepEqual(await get(() => fixture.calls.filter(c => c.name === "manage_selection").map(c => c.arguments.op)),["preview"]);
});

test("a pending-only selection can be recovered without claiming the tab is empty",async t => {
  const {el,get,click,wait} = await fixture(t);
  await get(() => {
    fixture.missing = ["codemap_presentation"];
    fixture.files = [];
    fixture.pendingPaths = ["Sources/Waiting.swift"];
  });
  await click("startSelection");
  await wait("fileCount","CodeMaps pending");
  assert.equal(await el("emptySelection").isVisible(),false);
  await el("mapsTitle").click();
  await wait("pendingMaps","Waiting.swift");
  await el("pendingMaps").getByText("Use full file").click();
  await wait("fileCount","1 selected file");
  await wait("fileList","Waiting.swift");
  await el("fileList").locator(".badge.full").waitFor();
  assert.equal(await el("maps").isVisible(),false);
  assert.equal(await el("pendingMaps").textContent(),"");
  assert.deepEqual(await get(() => fixture.calls.filter(c => c.name === "manage_selection").map(c => [c.arguments.op,c.arguments.paths])),[["promote",["Sources/Waiting.swift"]]]);
});

test("saved projects are opt-in, filtered, paged and confirmed before opening from the chooser",async t => {
  const {el,click,wait,get,shot} = await fixture(t,{empty:true,saved:true,savedCount:122,width:362,height:740});
  await wait("pickerHint","Choose a saved project");
  assert.equal(await el("filter").isVisible(),false);
  assert.deepEqual(await get(() => fixture.calls),[]);
  await shot("empty-chooser");
  await click("savedProjects");
  await wait("pickerHint","123 projects");
  assert.equal(await el("choices").locator(".choiceMain").count(),10);
  assert.equal(await el("back").isVisible(),true);
  await shot("saved-projects");
  await click("nextProjects");
  await wait("pickerHint","11–20 of 123 projects");
  assert.equal(await el("choices").locator(".choiceMain").count(),10);
  assert.doesNotMatch(await el("choices").textContent(),/Birch/);
  await click("previousProjects");
  await wait("choices","Birch");
  await el("filter").fill("Archived");
  await wait("pickerHint","No matches");
  await el("filter").fill("Birch");
  await el("filter").press("Enter");
  await wait("routeChange","Open Birch");
  assert.deepEqual(await get(() => fixture.calls.map(c => c.arguments.action)),["list"]);
  await click("back");
  assert.equal(await el("filter").inputValue(),"Birch");
  await click("back");
  await wait("pickerHint","Choose a saved project");
  await click("savedProjects");
  await el("choices").getByText("Birch",{exact:true}).click();
  await el("routeChange").getByText("Open in new window").click();
  await wait("projectTitle","Birch");
  await wait("tabLabel","Sources");
  const calls = await get(() => fixture.calls);
  assert.deepEqual(calls.map(c => c.name+"/"+(c.arguments.action || c.arguments.op)),[
    "manage_workspaces/list","manage_workspaces/list","bind_context/list","manage_workspaces/list",
    "manage_workspaces/switch","bind_context/list"
  ]);
  assert.deepEqual(calls.at(-2).arguments,{action:"switch",workspace:"cdef0000-0000-4000-8000-000000000003",
    open_in_new_window:true,_rawJSON:true});
  await click("startSelection");
  await wait("fileCount","3 selected files");
  assert.equal((await get(() => fixture.calls.at(-1))).arguments.context_id,"CCBB0000-0000-4000-8000-000000000003");
  await click("back");
  await wait("projectTitle","Birch");
});

test("saved navigation restores the open-project filter and changed roots cancel a proposed open",async t => {
  const {el,get,wait,click} = await fixture(t,{saved:true});
  await click("changeProject");
  await el("filter").fill("Atla");
  await click("savedProjects");
  await wait("pickerTitle","Saved projects");
  await click("back");
  await wait("pickerTitle","Choose a project");
  assert.equal(await el("filter").inputValue(),"Atla");
  await click("savedProjects");
  await el("choices").getByText("Birch",{exact:true}).click();
  await get(() => { fixture.saved[0].repo_paths = ["/Projects/Changed"]; });
  await el("routeChange").getByText("Open in new window").click();
  await wait("notice","project changed");
  await wait("choices","/Projects/Changed");
  assert.equal(await get(() => fixture.calls.some(c => c.arguments.action==="switch")),false);
  await click("home");
  await wait("projectTitle","Atlas");
});

test("a saved project is never opened by a late preflight after Back",async t => {
  const {el,get,wait,page,click} = await fixture(t,{saved:true});
  await click("changeProject");
  await click("savedProjects");
  await el("choices").getByText("Birch",{exact:true}).click();
  await get(() => { fixture.hold = "manage_workspaces"; fixture.holdOp = "list"; });
  await el("routeChange").getByText("Open in new window").click();
  await page.waitForFunction(() => !!fixture.pending);
  await click("back");
  await get(() => { fixture.hold = null; fixture.send(fixture.pending); });
  await wait("pickerHint","2 projects");
  await click("home");
  await wait("projectTitle","Atlas");
  assert.equal(await get(() => fixture.calls.some(c => c.arguments.action==="switch")),false);
});

test("uncertain or mismatched window replies cannot read a tab or repeat the open",async t => {
  for (const key of ["wrongWindow","lostOpen"]) {
    const {el,wait,get,click} = await fixture(t,{saved:true});
    await click("changeProject");
    await click("savedProjects");
    await el("choices").getByText("Birch",{exact:true}).click();
    await get(k => { fixture[k] = true; },key);
    await el("routeChange").getByText("Open in new window").click();
    await wait("notice",key==="wrongWindow"?"not confirmed":"Check CE and refresh");
    assert.equal(await el("routeChange").isVisible(),false);
    assert.equal(await el("startSelection").isVisible(),false);
    await click("refresh");
    await wait("projectTitle","Birch");
    const calls = await get(() => fixture.calls);
    assert.equal(calls.filter(c => c.arguments.action === "switch").length,1);
    assert.ok(calls.every(c => ["bind_context","manage_workspaces"].includes(c.name)));
  }
});

test("fixed connections and disabled workspace access keep saved choices unavailable",async t => {
  for (const options of [{fixed:true,bound:true},{bound:true},{disabled:"manage_workspaces"}]) {
    const {el,get,wait,click} = await fixture(t,{saved:true,...options});
    await click("changeProject");
    await wait("pickerHint","2 projects");
    assert.equal(await el("savedProjects").isVisible(),false);
    assert.deepEqual(await get(() => fixture.calls),[]);
  }
});

test("revoking saved workspace access discards its list and search on refresh",async t => {
  const {el,get,wait,click} = await fixture(t,{saved:true});
  await click("changeProject");
  await click("savedProjects");
  await wait("choices","Birch");
  await el("filter").fill("Birch");
  await click("refresh");
  await wait("pickerHint","1 project");
  assert.equal(await el("filter").inputValue(),"Birch");
  await get(() => { fixture.tools = fixture.tools.filter(n => n !== "manage_workspaces"); });
  await click("refresh");
  await wait("pickerTitle","Choose a project");
  assert.equal(await el("filter").inputValue(),"");
  assert.equal((await el("choices").textContent()).includes("Birch"),false);
  assert.equal(await el("savedProjects").isVisible(),false);
});

test("an initializing graph keeps Read lines available and a single changed file is singular",async t => {
  const {el,get,wait,click} = await fixture(t,{singular:true});
  await click("startChanges");
  await wait("diffNote","1 file (+3 -1)");
  await click("home");
  await el("quickQuery").fill("Parser");
  await click("quickSearch");
  await el("results").getByText("Inspect").click();
  await get(() => { fixture.pendingIndex = true; });
  await click("structure");
  await wait("notice","CE is still indexing");
  assert.equal(await el("askSource").isVisible(),false);
  await click("read");
  await wait("source","func load");
});
