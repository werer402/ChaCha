"use strict";

const $ = (id) => document.getElementById(id);
const sections = [
  ["home", "Обзор", "◈"], ["documents", "Документы", "▤"], ["cards", "Карты", "▱"],
  ["accounts", "Счета", "◉"], ["parties", "Контрагенты", "◇"], ["services", "Сервисы", "✧"],
  ["tax", "Налоги", "▥"], ["search", "Поиск", "⌕"], ["help", "Помощь", "?"]
];
const state = { token: "", snapshot: null, route: "home", filters: {}, busy: false, clarification: "", publicQuery: "" };
const formatAmount = new Intl.NumberFormat("ru-BY", {style: "currency", currency: "BYN"});
const money = (value) => formatAmount.format(value / 100);
const active = () => state.snapshot.Organizations.find((org) => org.ID === state.snapshot.Active);

function element(tag, props = {}, ...items) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === undefined || value === null || value === false) continue;
    if (key === "className") node.className = value;
    else if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else if (value === true) node.setAttribute(key, "");
    else node.setAttribute(key, value);
  }
  node.append(...items.flat().filter((item) => item !== undefined && item !== null));
  return node;
}
function button(text, handler, style = "secondary") {
  return element("button", {type:"button", className:style, onclick:handler}, text);
}
function link(text, href, style) {
  return element("a", {href, className:style, target:href.startsWith("https:") ? "_blank" : undefined, rel:"noopener noreferrer"}, text);
}
function card(...items) { return element("section", {className:"card"}, ...items); }
function heading(title, text) {
  return element("div", {className:"heading"}, element("h1", {}, title), element("p", {}, text));
}
function message(text, user = false, extra) {
  $("messages").append(element("div", {className:user ? "message user" : "message"}, text, extra));
  $("messages").scrollTop = $("messages").scrollHeight;
}
let noticeTimer;
function notify(text) {
  if (!text) return;
  $("notice").textContent = text;
  $("notice").hidden = false;
  clearTimeout(noticeTimer);
  noticeTimer = setTimeout(() => { $("notice").hidden = true; }, 5300);
}
async function request(path, data, mime = "application/json") {
  const options = data === undefined ? {} : {
    method:"POST", headers:{"Content-Type":mime,"X-Chacha-Token":state.token},
    body:mime === "application/json" ? JSON.stringify(data) : data
  };
  const response = await fetch(path, options);
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || "Запрос не выполнен");
  return result;
}
async function action(op, values = {}, announce = true) {
  const result = await request("/api/action", {Op:op, Org:active().ID, ...values});
  state.snapshot = result.Snapshot;
  render();
  if (announce) notify(result.Text);
  return result;
}
async function safe(callback) {
  try { await callback(); } catch (error) { notify(error.message); }
}
function controls(...items) { return element("div", {className:"controls"}, ...items); }
function metric(label, value) { return card(element("p",{className:"muted"},label),element("strong",{className:"metric"},value)); }
function grid(...items) { return element("div",{className:"grid"},...items); }
function tag(status) {
  const className = status === "Исполнен" ? "tag good" : status === "Отклонён" ? "tag bad" : "tag";
  return element("span",{className},status);
}
function details(entries) {
  return element("dl",{},entries.flatMap(([label, value]) => [element("dt",{},label),element("dd",{},value)]));
}
function table(headers, rows) {
  return element("div",{className:"table-wrap"},element("table",{},
    element("thead",{},element("tr",{},headers.map((value) => element("th",{scope:"col"},value)))),
    element("tbody",{},rows.map((row) => element("tr",{},row.map((value) => element("td",{},value)))))
  ));
}
function select(label, options, value, change) {
  const node = element("select",{"aria-label":label, onchange:change},options.map(([id,text])=>element("option",{value:id},text)));
  node.value = value;
  return node;
}
function field(name, input) { return element("label",{className:"field"},name,input); }
function docRow(doc) {
  return [element("div",{},doc.Recipient,element("small",{},doc.Purpose)),doc.Date,
    doc.Amount ? money(doc.Amount) : "—",tag(doc.Status),
    button(doc.Favorite ? "★ Открыть" : "Открыть",() => showDoc(doc), "quiet")];
}
function render() {
  const org = active();
  const id = location.hash.slice(1);
  state.route = sections.some(([key]) => key === id) ? id : "home";
  $("nav").replaceChildren(...sections.map(([key,label,icon])=>element("a",{href:"#"+key,"aria-current":key === state.route ? "page" : undefined},
    element("span",{className:"nav-icon","aria-hidden":"true"},icon),label)));
  $("org").replaceChildren(...state.snapshot.Organizations.map(({ID,Name})=>element("option",{value:ID},Name)));
  $("org").value = org.ID;
  $("role").textContent = org.Role;
  const pages = {home, documents, cards, accounts, parties, services, tax, search, help};
  $("content").replaceChildren(...pages[state.route](org));
}
function fill(text) {
  $("prompt").value = text;
  $("prompt").focus();
}
function home(org) {
  const total = org.Accounts.reduce((sum, account) => sum + account.Available, 0);
  const executed = org.Documents.filter((doc) => doc.Status === "Исполнен" && doc.Amount);
  return [
    heading("Обзор бизнеса",org.Name),
    element("section",{className:"hero"},element("p",{},"Доступно на счетах"),element("strong",{},money(total)),
      controls(button("Перевод на карту",() => transferForm(), "secondary"),button("Платёж поставщику",() => transferForm(false),"quiet"))),
    grid(metric("Счетов в BYN",String(org.Accounts.length)),metric("Исполненных операций",String(executed.length)),metric("Пакет услуг",org.Package)),
    card(element("div",{className:"row between"},element("h2",{},"Последние документы"),link("Все документы","#documents")),
      table(["Получатель","Дата","Сумма","Статус",""],org.Documents.slice(0,4).map(docRow))),
    card(element("h2",{},"Прогноз до конца месяца"),element("p",{className:"muted"},"В расчёт входит известный расход на аренду."),
      controls(button("Спросить ChaCha",() => fill("Хватит ли денег до конца месяца?"))))
  ];
}
function documents(org) {
  const filters = state.filters;
  const visible = org.Documents.filter((doc) =>
    (!filters.status || doc.Status === filters.status) && (!filters.type || doc.Type === filters.type) &&
    (!filters.from || doc.Date >= filters.from) && (!filters.to || doc.Date <= filters.to) &&
    (!filters.favorite || doc.Favorite) && (!filters.query || [doc.Recipient,doc.Purpose,doc.ID].join(" ").toLowerCase().includes(filters.query.toLowerCase()))
  ).sort((a,b) => Number(b.Priority) - Number(a.Priority) || b.Date.localeCompare(a.Date));
  const paid = visible.filter((doc) => doc.Amount && doc.Status === "Исполнен");
  const sum = paid.reduce((total,doc)=>total+doc.Amount,0);
  const recipients = Map.groupBy ? Map.groupBy(paid,(doc)=>doc.Recipient) : paid.reduce((result,doc)=>result.set(doc.Recipient,[...(result.get(doc.Recipient)||[]),doc]),new Map());
  const chart = [...recipients.entries()].map(([label,group])=>[label,group.reduce((total,doc)=>total+doc.Amount,0)]).sort((a,b)=>b[1]-a[1]);
  const filterForm = element("form",{className:"controls", onsubmit:(event)=>{
    event.preventDefault();
    const data = new FormData(event.currentTarget);
    state.filters={status:data.get("status"), type:data.get("type"), from:data.get("from"), to:data.get("to"), query:data.get("query"), favorite:data.has("favorite")};
    render();
  }},
  field("Поиск",element("input",{name:"query",value:filters.query,placeholder:"Получатель или номер"})),
  field("Статус",select("Статус",["","Черновик","Принят банком","Исполнен","Отклонён"].map((item)=>[item,item||"Все"]),filters.status||"")), 
  field("Тип",select("Тип",["","Платёжное поручение","Перевод на карту","Заявка","Заявление"].map((item)=>[item,item||"Все"]),filters.type||"")),
  field("С даты",element("input",{name:"from",type:"date",value:filters.from})),
  field("По дату",element("input",{name:"to",type:"date",value:filters.to})),
  element("label",{},element("input",{type:"checkbox",name:"favorite",checked:filters.favorite})," Избранное"),
  element("button",{className:"primary"},"Применить"),
  button("Сбросить",()=>{state.filters={};render();},"quiet"));
  filterForm.querySelector('[aria-label="Статус"]').name = "status";
  filterForm.querySelector('[aria-label="Тип"]').name = "type";
  return [
    heading("Документы","Поручения, переводы, заявки и заявления"),
    grid(metric("Документов по фильтру",String(visible.length)),metric("Исполнено платежей",String(paid.length)),metric("Исходящие · BYN",money(sum))),
    card(filterForm,
      visible.length ? table(["Получатель","Дата","Сумма","Статус",""],visible.map(docRow)) : element("p",{className:"muted"},"Документы по этим фильтрам не найдены."),
      controls(button("Обновить статусы",()=>safe(()=>action("refresh")),"quiet"),button("Новое поручение",()=>transferForm(false)))),
    card(element("h2",{},"Исполнено по получателям"),
      chart.length ? table(["Получатель","Сумма"],chart.map(([label,amount])=>[label,money(amount)])) : element("p",{className:"muted"},"По текущим фильтрам исполненных операций нет."))
  ];
}
function cards(org) {
  return [heading("Карты","Виртуальные бизнес-карты организации"),
    grid(...org.Cards.map((item)=>card(element("h2",{},item.Name+" •• "+item.Last4),
      tag(item.Blocked ? "Заблокирована" : "Активна"),element("p",{},"Лимит: "+money(item.Limit)),
      controls(button("Пополнить",()=>transferForm(true,item.ID)),button("Лимит и блокировка",()=>cardSettings(item),"quiet"))))),
    card(element("h2",{},"Операции по картам"),
      table(["Карта","Дата","Сумма","Статус",""],org.Documents.filter((doc)=>doc.Type==="Перевод на карту").map(docRow)))];
}
function accounts(org) {
  return [heading("Счета","Доступные остатки и настройки"),
    grid(...org.Accounts.map((item)=>card(element("h2",{},item.Name+" "+item.Number),
      element("strong",{className:"metric"},money(item.Available)),
      controls(button("Переименовать",()=>accountSettings(item),"quiet")))))];
}
function parties(org) {
  return [heading("Контрагенты","Справочник получателей организации"),card(table(["Название","УНП","Направление",""],
    org.Parties.map((p)=>[p.Name,p.UNP,p.Sector,button("Проверить",()=>showReport(p))])))];
}
const products = [
  ["salary","Зарплатный проект","Заявка на договор и статус её обработки."],
  ["currency","Валютный счёт","Открытие счёта для внешнеэкономических расчётов."],
  ["deposit","Депозит для бизнеса","Заявка на размещение свободных средств."],
  ["merchant","Торговый эквайринг","Заявка на подключение приёма платежей."]
];
function services(org) {
  const paid = org.Documents.filter((d)=>d.Amount>0 && d.Status==="Исполнен" && d.Date.slice(0,7) === localMonth()).length;
  return [heading("Продукты и сервисы","Витрина для бизнеса"),
    grid(...products.map(([id,title,copy])=>card(element("h2",{},title),element("p",{className:"muted"},copy),
      controls(button("Подготовить заявку",()=>startRequest(id)))))),
    card(element("h2",{},"Пакеты услуг"),element("p",{},"Текущий пакет: "+org.Package),
      element("p",{className:"muted"},"Сравнение на "+paid+" исполненных исходящих операциях текущего месяца. Тарифы демонстрационные."),
      table(["Пакет","Абонплата","За операцию","За месяц"],[
        ["Старт",money(0),money(180),money(paid*180)],["Бизнес",money(750),money(45),money(750+paid*45)]
      ]),controls(button("Подготовить заявку на смену",()=>startRequest("package"),"quiet"))),
    card(element("h2",{},"Зарплатный проект"),...salaryRows(org))];
}
function localMonth() {
  const date = new Date();
  return date.getFullYear()+"-"+String(date.getMonth()+1).padStart(2,"0");
}
function salaryRows(org) {
  const docs = org.Documents.filter((d)=>d.Purpose==="Зарплатный проект");
  return docs.length ? [table(["Заявка","Дата","Сумма","Статус",""],docs.map(docRow))] :
    [element("p",{className:"muted"},"Заявок на зарплатный договор пока нет.")];
}
function tax() {
  return [heading("Налоги","BiTax и консультационный поиск"),
    card(element("h2",{},"BiTax"),element("p",{className:"muted"},"Переход в налоговый сервис. Подключение кабинета в демо не настроено."),
      state.taxPortal ? link("Открыть налоговый портал",state.taxPortal,"primary") : element("p",{className:"hint"},"Адрес портала задаётся параметром tax_portal_url.")),
    card(element("h2",{},"Налоговые вопросы"),element("p",{className:"muted"},"Для запроса инструкции используйте раздел публичного поиска."),
      link("Открыть публичный поиск","#search","secondary"))];
}
function search() {
  const results = element("div",{className:"rows","aria-live":"polite"});
  const query = element("input",{id:"public-query",required:true,maxlength:150,value:state.publicQuery,placeholder:"Например, электронная подпись","aria-label":"Публичный запрос"});
  const go = element("button",{className:"primary"},"Искать");
  return [heading("Публичный поиск","Результаты из русской Википедии"),
    card(state.publicSearch ? element("form",{className:"controls",onsubmit:async (event)=>{
      event.preventDefault();
      go.disabled=true;
      state.publicQuery=query.value;
      results.textContent="Ищу…";
      try {
        const items=await request("/api/public-search",{query:query.value});
        results.replaceChildren(...(items.length ? items.map(([name,href])=>element("p",{},link(name,href))) :
          [element("p",{className:"muted"},"Результатов нет.")]));
      } catch (error) { results.textContent=error.message; }
      finally { go.disabled=false; }
    }},query,go) : element("p",{className:"muted"},"Поиск выключен. Для включения установите public_search в true."),
    state.publicSearch ? element("p",{className:"hint"},"Формулировка уйдёт во внешний источник. Вводите только общедоступные сведения.") : null,results)];
}
function help() {
  const audit = state.snapshot.Log.filter((entry) => entry.Organization === active().ID).reverse().slice(0,12);
  return [heading("Помощь","Подсказки по работе с бизнес-банком"),
    card(element("h2",{},"Подписание и приём"),element("p",{},"Поручения и заявки подтверждаются тестовой ЭЦП, переводы на карту — тестовым SMS-кодом."),
      element("p",{className:"muted"},"График приёма в демонстрации: рабочие дни, 09:00–17:00. Симулятор доступен во время показа.")),
    card(element("h2",{},"Журнал действий"),audit.length ? table(["Время","Событие","Документ","Подтверждение"],
      audit.map((entry)=>[new Date(entry.Time).toLocaleTimeString("ru-BY"),entry.Event,entry.Document,entry.Method||"—"])) :
      element("p",{className:"muted"},"Подтверждения и отправки появятся здесь."))];
}
function modal(title,...items) {
  $("modal").replaceChildren(element("div",{className:"row between"},element("h2",{id:"modal-heading"},title),button("Закрыть",()=>$("dialog").close(),"quiet")),...items);
  if (!$("dialog").open) $("dialog").showModal();
}
function form(items, submitText, submit) {
  const error = element("p",{className:"error",role:"alert"});
  const submitButton = element("button",{className:"primary"},submitText);
  return element("form",{onsubmit:async (event)=>{
    event.preventDefault();
    submitButton.disabled=true;
    error.textContent="";
    try { await submit(new FormData(event.currentTarget)); }
    catch (failure) { error.textContent=failure.message; }
    finally { submitButton.disabled=false; }
  }},...items,error,controls(submitButton));
}
function showDoc(doc) {
  const source = active().Accounts.find((a)=>a.ID===doc.AccountID);
  const fields = [["Документ",doc.ID],["Статус",doc.Status],["Организация",active().Name],["Получатель",doc.Recipient],
    ["Назначение",doc.Purpose],["Дата",doc.Date],...(doc.Amount ? [["Сумма",money(doc.Amount)],["Счёт списания",source.Name+" "+source.Number]] : [])];
  const saved = active().Documents.find((item)=>item.ID===doc.ID);
  const actions = [button("Печатная форма",()=>{
    $("paper").replaceChildren(element("h1",{},doc.Type),details(fields),element("p",{},"Демонстрационная печатная форма"));
    window.print();
  },"quiet")];
  if (doc.Status==="Черновик") {
    actions.push(button("Изменить",()=>editDoc(doc),"quiet"));
    if (!saved) actions.push(button("Сохранить черновик",()=>safe(async ()=>{
      const result=await action("save",{ID:doc.ID,Version:doc.Version});
      showDoc(result.Draft);
    }),"quiet"));
    actions.push(button(doc.Type==="Перевод на карту" ? "Подтвердить по SMS" : "Подписать и отправить",()=>safe(()=>startConfirmation(doc)),"primary"));
  }
  if (saved) {
    actions.push(button(saved.Favorite ? "Убрать из избранного" : "В избранное",()=>safe(async ()=>{
      await action("favorite",{ID:doc.ID});
      showDoc(active().Documents.find((item)=>item.ID===doc.ID));
    }),"quiet"));
    actions.push(button(saved.Priority ? "Снять приоритет" : "Задать приоритет",()=>safe(async ()=>{
      await action("priority",{ID:doc.ID});
      showDoc(active().Documents.find((item)=>item.ID===doc.ID));
    }),"quiet"));
  }
  modal(doc.Type,details(fields),doc.Amount && doc.Status==="Черновик" ?
    element("p",{className:"muted"},"Ожидаемый доступный остаток: "+money(source.Available-doc.Amount)) : null,controls(...actions));
}
function editDoc(doc) {
  modal("Изменить черновик",form([
    doc.Amount ? field("Сумма в BYN",element("input",{name:"amount",required:true,type:"number",min:"0.01",step:"0.01",value:doc.Amount/100})) : null,
    field("Назначение",element("input",{name:"purpose",required:true,maxlength:180,value:doc.Purpose}))
  ],"Сохранить",async (data)=>{
    const result=await action("edit",{ID:doc.ID,Version:doc.Version,Amount:Math.round(Number(data.get("amount"))*100),Purpose:data.get("purpose")});
    showDoc(result.Draft);
  }));
}
async function startConfirmation(doc) {
  const method=doc.Type==="Перевод на карту" ? "SMS" : "ЭЦП";
  const challenge=await action("challenge",{ID:doc.ID,Version:doc.Version,Method:method},false);
  modal(method==="SMS" ? "Подтверждение по SMS" : "Подписание ЭЦП",
    details([["Организация",active().Name],["Получатель",doc.Recipient],["Сумма",doc.Amount ? money(doc.Amount) : "—"],["Документ",doc.ID]]),
    element("p",{className:"hint"},method==="SMS" ?
      "Имитация SMS. Тестовый код: "+challenge.DemoCode+" (две минуты)." :
      "Демонстрационная подпись. Будет использован тестовый сертификат."),
    form([method==="SMS" ? field("SMS-код",element("input",{name:"code",required:true,inputmode:"numeric",pattern:"[0-9]{6}",maxlength:6,autocomplete:"one-time-code"})) : null],
      method==="SMS" ? "Подтвердить перевод" : "Подписать тестовой ЭЦП",async (data)=>{
        const result=await action("confirm",{ID:doc.ID,Version:doc.Version,Method:method,Challenge:challenge.Challenge,
          Code:method==="SMS" ? data.get("code") : "demo-signature"});
        message(result.Text);
        showDoc(result.Draft);
      })
  );
}
function transferForm(toCard = true, target) {
  const org=active();
  const candidates=toCard ? org.Cards.map((item)=>[item.ID,item.Name+" •• "+item.Last4]) : org.Parties.map((item)=>[item.ID,item.Name]);
  const destination=select("Получатель",candidates,target||candidates[0]?.[0]);
  destination.name="target";
  const account=select("Счёт списания",org.Accounts.map((item)=>[item.ID,item.Name+" "+item.Number]),org.Accounts[0].ID);
  account.name="account";
  modal(toCard ? "Перевод на бизнес-карту" : "Платёж контрагенту",form([
    field("Счёт списания",account),field(toCard ? "Карта" : "Получатель",destination),
    field("Сумма в BYN",element("input",{type:"number",required:true,min:"0.01",step:"0.01",name:"amount"})),
    toCard ? null : field("Назначение",element("input",{name:"purpose",required:true,maxlength:180}))
  ],"Подготовить черновик",async (data)=>{
    const result=await action(toCard?"prepare_card":"prepare_payment",{
      Account:data.get("account"),Target:data.get("target"),Amount:Math.round(Number(data.get("amount"))*100),Purpose:data.get("purpose")||""
    });
    showDoc(result.Draft);
  }));
}
function accountSettings(account) {
  modal("Название счёта",form([field("Название",element("input",{name:"name",required:true,maxlength:40,value:account.Name}))],
    "Сохранить",async (data)=>{await action("rename_account",{Account:account.ID,Name:data.get("name")});$("dialog").close();}));
}
function cardSettings(item) {
  modal(item.Name+" •• "+item.Last4,
    form([field("Лимит в BYN",element("input",{type:"number",min:"0.01",step:"0.01",required:true,name:"limit",value:item.Limit/100}))],
      "Сохранить лимит",async (data)=>{await action("card_limit",{Target:item.ID,Amount:Math.round(Number(data.get("limit"))*100)});$("dialog").close();}),
    controls(button(item.Blocked ? "Разблокировать тестовую карту" : "Заблокировать тестовую карту",()=>safe(async ()=>{
      await action("card_block",{Target:item.ID});$("dialog").close();
    }),"quiet")));
}
function showReport(item) {
  modal("Проверка контрагента",
    details([["Контрагент",item.Name],["УНП",item.UNP],["Отрасль",item.Sector],["Источник","Демонстрационный справочник ChaCha"],
      ["На дату",new Date().toLocaleDateString("ru-BY")],["Госреестры","Не подключены"],["Финансовое состояние","Данных недостаточно"]]),
    element("p",{className:"hint"},"Этот отчёт подтверждает только наличие записи в справочнике. Он не оценивает надёжность компании."));
}
async function startRequest(product) {
  await safe(async ()=>showDoc((await action("prepare_request",{Target:product})).Draft));
}
function addSuggestions() {
  const choices = [
    ["Баланс","Покажи баланс"],["Последний платёж","Найди последний платёж"],["Прогноз","Хватит ли денег до конца месяца?"]
  ];
  $("suggestions").replaceChildren(...choices.map(([label,prompt])=>button(label,()=>fill(prompt),"quiet")));
}
$("chat").addEventListener("submit",async (event)=>{
  event.preventDefault();
  const text=$("prompt").value.trim();
  if (!text || state.busy || !state.snapshot) return;
  const org=active().ID;
  state.busy=true;
  $("send").disabled=true;
  $("prompt").value="";
  message(text,true);
  const clarification=state.clarification;
  state.clarification="";
  try {
    const result=await request("/api/chat",{Org:org,Text:text,Clarify:clarification});
    if (active().ID!==org) return;
    state.snapshot=result.Snapshot;
    if (result.NeedsClarification) state.clarification=[clarification,text].filter(Boolean).join(" ").slice(-800);
    $("mode").textContent=result.Mode;
    let extra;
    if (result.Draft) {
      extra=button("Открыть черновик",()=>{
        if (active().ID!==org) {notify("Переключитесь на исходную организацию.");return;}
        showDoc(active().Documents.find((doc)=>doc.ID===result.Draft.ID)||result.Draft);
      });
    } else if (result.PublicQuery) {
      extra=button("Открыть публичный поиск",()=>{
        state.publicQuery=result.PublicQuery;
        location.hash="search";
        render();
      });
    }
    message(result.Text,false,extra);
    render();
  } catch (error) { message(error.message); }
  finally { state.busy=false; $("send").disabled=false; }
});

let recording;
let recordingTimer;
$("mic").addEventListener("click",async ()=>{
  if (recording?.state==="recording") {recording.stop();return;}
  if (!navigator.mediaDevices?.getUserMedia || !window.MediaRecorder) {
    $("voice-status").textContent="Запись недоступна в этом браузере. Попробуйте Edge или Chrome.";
    return;
  }
  $("mic").disabled=true;
  try {
    const stream=await navigator.mediaDevices.getUserMedia({audio:true});
    try {
      const recorder=new MediaRecorder(stream);
      recording=recorder;
      const parts=[];
      recorder.addEventListener("dataavailable",(event)=>{if(event.data.size)parts.push(event.data);});
      recorder.addEventListener("stop",async ()=>{
        clearTimeout(recordingTimer);
        stream.getTracks().forEach((track)=>track.stop());
        $("mic").disabled=true;
        $("mic").setAttribute("aria-pressed","false");
        $("mic").textContent="● Микрофон";
        $("voice-status").textContent="Распознаю запись локально…";
        try {
          const result=await request("/api/voice",new Blob(parts,{type:recorder.mimeType}),"application/octet-stream");
          fill(result.text);
          $("voice-status").textContent="Проверьте текст и нажмите «Отправить».";
        } catch (error) { $("voice-status").textContent=error.message; }
        finally { $("mic").disabled=false; }
      });
      recorder.start();
      recordingTimer=setTimeout(()=>{if(recorder.state==="recording")recorder.stop();},20000);
      $("mic").setAttribute("aria-pressed","true");
      $("mic").textContent="■ Завершить запись";
      $("mic").disabled=false;
      $("voice-status").textContent="Идёт запись. До 20 секунд.";
    } catch (error) { stream.getTracks().forEach((track)=>track.stop());throw error; }
  } catch (error) {
    $("mic").disabled=false;
    $("voice-status").textContent="Не удалось открыть микрофон. Проверьте разрешение в браузере.";
  }
});
$("org").addEventListener("change",()=>safe(async ()=>{
  await action("switch",{Target:$("org").value});
  if ($("dialog").open) $("dialog").close();
  $("messages").replaceChildren();
  $("prompt").value="";
  state.filters={};
  state.clarification="";
  render();
  message("Вы работаете от имени "+active().Name+".");
}));
window.addEventListener("hashchange",()=>{if(state.snapshot)render();});
async function bootstrap() {
  try {
    const result=await request("/api/bootstrap");
    state.token=result.token;
    state.snapshot=result.snapshot;
    state.publicSearch=result.public_search;
    state.taxPortal=result.tax_portal_url;
    render();
    addSuggestions();
    message("Помогу найти платёж, проверить остаток или подготовить перевод. Можно написать или продиктовать запрос.");
  } catch (error) {
    $("content").textContent="Не удалось подключиться к локальному бизнес-банку: "+error.message;
  }
}
bootstrap();
