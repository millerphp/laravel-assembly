// Docs niceties: syntax highlighting, copy buttons, heading anchors, "On this page".
(function () {
  const esc = s => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

  const MNEMONICS = 'movk|movz|mov|ldrb|ldrh|ldur|ldr|ldp|strb|strh|str|stp|adrp|adds|add|subs|sub|cmp|cmn|csel|cset|cbnz|cbz|tbnz|tbz|blr|bl|br|ret|b\\.[a-z]{2}|b|madd|msub|mul|udiv|sdiv|and|orr|eor|lsl|lsr|asr|rev16|sxtw|svc|nop';
  const RULES = {
    asm: [
      [/\/\/.*$/, 'comment'],
      [/"(?:\\.|[^"\\])*"/, 'string'],
      [/^[ \t]*[A-Za-z_.$][\w.$]*:|^[ \t]*\d+:/, 'label'],
      [/(?:^|\s)\.[a-z_][\w]*/, 'directive'],
      [/\b(?:Route_get|Route_post|Route_put|Route_delete|ROUTES_BEGIN|ROUTES_END|FN|ENTER|LEAVE|LSTR|LA|LDG|STG|VIEW|WITH_LIT|WITH_CSTR)\b/, 'macro'],
      [/\b(?:[xw](?:30|[12]?\d)|sp|xzr|wzr|lr|fp)\b/, 'register'],
      [/#-?(?:0x[0-9a-fA-F]+|\d+)|\b\d+[fb]\b/, 'number'],
      [new RegExp('\\b(?:' + MNEMONICS + ')\\b'), 'keyword'],
    ],
    blade: [
      [/\{\{--[\s\S]*?--\}\}/, 'comment'],
      [/\{\{[\s\S]*?\}\}|\{!![\s\S]*?!!\}/, 'echo'],
      [/@[a-z]+/, 'directive'],
      [/<\/?[a-zA-Z][\w.-]*|\/?>/, 'tag'],
      [/"[^"]*"|'[^']*'/, 'string'],
      [/\$\w+/, 'var'],
    ],
    shell: [
      [/#.*$/, 'comment'],
      [/"[^"]*"|'[^']*'/, 'string'],
      [/^\$ /, 'label'],
      [/(?:^|\s)--?[\w-]+(?:=\S*)?/, 'directive'],
      [/\.\/artisan|\b(?:make|curl|lldb|xcode-select|cd|git|ab)\b/, 'keyword'],
    ],
    ini: [
      [/#.*$/, 'comment'],
      [/^[A-Z_]+(?==)/, 'var'],
      [/"[^"]*"/, 'string'],
      [/\b\d+\b/, 'number'],
    ],
    http: [
      [/^HTTP\/1\.1 .*$/, 'keyword'],
      [/^[\w-]+(?=:)/, 'var'],
      [/"(?:\\.|[^"\\])*"/, 'string'],
      [/\b\d+\b/, 'number'],
    ],
  };
  RULES.json = RULES.http;

  function highlight(code, rules) {
    const re = new RegExp(rules.map(r => '(' + r[0].source + ')').join('|'), 'gm');
    let out = '', last = 0, m;
    while ((m = re.exec(code))) {
      if (m[0] === '') { re.lastIndex++; continue; }
      const i = m.slice(1).findIndex(g => g !== undefined);
      out += esc(code.slice(last, m.index)) + '<span class="tok-' + rules[i][1] + '">' + esc(m[0]) + '</span>';
      last = re.lastIndex;
    }
    return out + esc(code.slice(last));
  }

  document.querySelectorAll('pre > code').forEach(code => {
    const lang = ((code.className.match(/language-(\w+)/) || [])[1]) || '';
    const text = code.textContent.replace(/^\n/, '').replace(/\s+$/, '');
    code.innerHTML = RULES[lang] ? highlight(text, RULES[lang]) : esc(text);
    const pre = code.parentElement, wrap = document.createElement('div');
    wrap.className = 'codeblock';
    pre.replaceWith(wrap);
    wrap.innerHTML = '<span class="lang">' + (lang || 'text') + '</span><button class="copy" type="button">Copy</button>';
    wrap.appendChild(pre);
    wrap.querySelector('.copy').onclick = e => {
      navigator.clipboard.writeText(text);
      e.target.textContent = 'Copied';
      setTimeout(() => (e.target.textContent = 'Copy'), 1200);
    };
  });

  const body = document.getElementById('docs-body'), toc = document.getElementById('docs-toc');
  if (!body || !toc) return;
  const heads = body.querySelectorAll('h2, h3');
  if (heads.length) toc.innerHTML = '<h5>On this page</h5>';
  heads.forEach(h => {
    const id = h.id || h.textContent.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
    h.id = id;
    h.insertAdjacentHTML('afterbegin', '<a class="anchor" href="#' + id + '">#</a>');
    const a = document.createElement('a');
    a.href = '#' + id;
    a.textContent = h.textContent.replace(/^#/, '');
    if (h.tagName === 'H3') a.style.paddingLeft = '12px';
    toc.appendChild(a);
  });
})();
