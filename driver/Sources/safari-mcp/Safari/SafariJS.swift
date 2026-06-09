import Foundation

/// Builders for the JavaScript we inject via `do JavaScript`. Each returns a self-contained
/// IIFE that returns a string (plain text or a JSON string), so results survive AppleScript's
/// text coercion. Arguments are injected as JSON-encoded JS string literals to avoid escaping
/// bugs and injection.
enum SafariJS {

    /// Encode a Swift string as a JS string literal (valid JSON string == valid JS string).
    static func literal(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed]),
            let str = String(data: data, encoding: .utf8)
        {
            return str
        }
        return "\"\""
    }

    /// document.body.innerText, capped.
    static func pageText(maxChars: Int) -> String {
        """
        (function(){
          var t = document.body ? document.body.innerText : "";
          return String(t).slice(0, \(maxChars));
        })()
        """
    }

    /// Snapshot of visible, interactive elements. Tags each with data-smcp-ref so later
    /// click/type calls can target it by ref. Returns a JSON string.
    static func snapshot(maxElements: Int) -> String {
        """
        (function(){
          var sel = 'a[href],button,input,textarea,select,[role=button],[role=link],[role=tab],[role=menuitem],[onclick],[contenteditable]';
          var nodes = Array.prototype.slice.call(document.querySelectorAll(sel));
          var out = []; var i = 0;
          for (var k = 0; k < nodes.length && out.length < \(maxElements); k++) {
            var el = nodes[k];
            var rect = el.getBoundingClientRect();
            if (rect.width === 0 && rect.height === 0) continue;
            var st = window.getComputedStyle(el);
            if (st.display === 'none' || st.visibility === 'hidden') continue;
            i++; var ref = 'e' + i; el.setAttribute('data-smcp-ref', ref);
            // Prefer stable identifiers; never leak a password field's value, and only
            // fall back to a non-password input value when there's no label.
            var name = el.getAttribute('aria-label') || el.getAttribute('placeholder') ||
                       el.getAttribute('name') || '';
            if (!name) {
              if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
                name = el.type === 'password' ? '' : String(el.value || '');
              } else {
                name = el.innerText || '';
              }
            }
            var item = { ref: ref, tag: el.tagName.toLowerCase(),
                         name: String(name).trim().slice(0,140) };
            var type = el.getAttribute('type'); if (type) item.type = type;
            var role = el.getAttribute('role'); if (role) item.role = role;
            var href = el.getAttribute('href'); if (href) item.href = href;
            out.push(item);
          }
          return JSON.stringify({ url: location.href, title: document.title,
                                  count: out.length, elements: out });
        })()
        """
    }

    /// Find elements by CSS selector, falling back to case-insensitive visible-text match.
    static func find(query: String, max: Int) -> String {
        """
        (function(){
          var q = \(literal(query));
          var nodes = []; var selectorValid = true;
          try { nodes = Array.prototype.slice.call(document.querySelectorAll(q)); }
          catch(e) { selectorValid = false; }
          if (!selectorValid) {
            var all = document.querySelectorAll('a,button,input,textarea,select,[role],label,h1,h2,h3,summary');
            var lq = q.toLowerCase();
            for (var k = 0; k < all.length; k++) {
              var el = all[k];
              var txt = (el.innerText || el.value || el.getAttribute('aria-label') || '');
              if (txt && String(txt).toLowerCase().indexOf(lq) >= 0) nodes.push(el);
            }
          }
          var out = []; var i = 0;
          for (var k = 0; k < nodes.length && out.length < \(max); k++) {
            var el = nodes[k]; i++; var ref = 'f' + i; el.setAttribute('data-smcp-ref', ref);
            out.push({ ref: ref, tag: el.tagName.toLowerCase(),
                       text: String(el.innerText || el.value || '').trim().slice(0,140),
                       href: el.getAttribute('href') || undefined });
          }
          return JSON.stringify({ query: q, count: out.length, matches: out });
        })()
        """
    }

    /// JS that assigns `el` from whichever locator the caller supplied (ref > selector > text).
    private static func resolver(ref: String?, selector: String?, text: String?) -> String {
        if let ref {
            return
                "var el = document.querySelector('[data-smcp-ref=' + CSS.escape(\(literal(ref))) + ']');"
        }
        if let selector {
            return "var el = document.querySelector(\(literal(selector)));"
        }
        if let text {
            return """
                var __t = \(literal(text)).toLowerCase(); var el = null;
                var cand = document.querySelectorAll('a,button,input,[role=button],[role=link],summary,label');
                for (var k=0;k<cand.length;k++){ var c=cand[k];
                  var s=(c.innerText||c.value||c.getAttribute('aria-label')||'');
                  if (s && String(s).toLowerCase().indexOf(__t)>=0){ el=c; break; } }
                """
        }
        return "var el = null;"
    }

    static func click(ref: String?, selector: String?, text: String?) -> String {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: text))
          if (!el) return JSON.stringify({ ok:false, error:'element not found' });
          el.scrollIntoView({ block:'center', inline:'center' });
          el.click();
          return JSON.stringify({ ok:true, tag: el.tagName.toLowerCase(),
                                  text: String(el.innerText||el.value||'').trim().slice(0,80) });
        })()
        """
    }

    static func type(text value: String, ref: String?, selector: String?, locatorText: String?, submit: Bool)
        -> String
    {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: locatorText))
          if (!el) return JSON.stringify({ ok:false, error:'element not found' });
          el.focus();
          var val = \(literal(value));
          if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
            // Use the native prototype setter so frameworks (React) see the change.
            var proto = (el instanceof HTMLTextAreaElement) ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var d = Object.getOwnPropertyDescriptor(proto, 'value');
            if (d && d.set) { d.set.call(el, val); } else { el.value = val; }
            el.dispatchEvent(new Event('input', { bubbles:true }));
            el.dispatchEvent(new Event('change', { bubbles:true }));
          } else if (el.isContentEditable) {
            el.textContent = val;
            el.dispatchEvent(new Event('input', { bubbles:true }));
          } else if ('value' in el) {
            // e.g. <select> and custom elements — plain assignment, no input prototype setter
            // (which would throw an illegal-invocation on a non-input/textarea).
            el.value = val;
            el.dispatchEvent(new Event('input', { bubbles:true }));
            el.dispatchEvent(new Event('change', { bubbles:true }));
          } else {
            return JSON.stringify({ ok:false, error:'element is not editable' });
          }
          if (\(submit ? "true" : "false")) {
            var f = el.form;
            if (f) { f.requestSubmit ? f.requestSubmit() : f.submit(); }
            else {
              var opts = { key:'Enter', code:'Enter', keyCode:13, which:13, bubbles:true, cancelable:true };
              el.dispatchEvent(new KeyboardEvent('keydown', opts));
              el.dispatchEvent(new KeyboardEvent('keypress', opts));
              el.dispatchEvent(new KeyboardEvent('keyup', opts));
            }
          }
          return JSON.stringify({ ok:true });
        })()
        """
    }

    /// Set a form control's value/checked state (checkbox/radio, select, input, textarea,
    /// contenteditable), dispatching input/change so frameworks observe it. (form_input parity.)
    static func setValue(value: String, ref: String?, selector: String?) -> String {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: nil))
          if (!el) return JSON.stringify({ ok:false, error:'element not found' });
          var raw = \(literal(value));
          if (el.focus) el.focus();
          var t = (el.type || '').toLowerCase();
          if (el instanceof HTMLInputElement && (t === 'checkbox' || t === 'radio')) {
            el.checked = (raw === 'true' || raw === '1' || raw === 'on' || raw === 'checked');
            el.dispatchEvent(new Event('input', { bubbles:true }));
            el.dispatchEvent(new Event('change', { bubbles:true }));
          } else if (el instanceof HTMLSelectElement) {
            var set = false;
            for (var i=0;i<el.options.length;i++){ var o=el.options[i];
              if (o.value === raw || o.text === raw){ el.selectedIndex = i; set = true; break; } }
            if (!set) el.value = raw;
            el.dispatchEvent(new Event('input', { bubbles:true }));
            el.dispatchEvent(new Event('change', { bubbles:true }));
          } else if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
            var proto = (el instanceof HTMLTextAreaElement) ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var d = Object.getOwnPropertyDescriptor(proto, 'value');
            if (d && d.set) { d.set.call(el, raw); } else { el.value = raw; }
            el.dispatchEvent(new Event('input', { bubbles:true }));
            el.dispatchEvent(new Event('change', { bubbles:true }));
          } else if (el.isContentEditable) {
            el.textContent = raw;
            el.dispatchEvent(new Event('input', { bubbles:true }));
          } else {
            return JSON.stringify({ ok:false, error:'element is not a settable control' });
          }
          return JSON.stringify({ ok:true, tag: el.tagName.toLowerCase(), type: t || undefined });
        })()
        """
    }

    /// Scroll to an element (ref/selector) or by a direction/amount over the window.
    static func scroll(ref: String?, selector: String?, direction: String, amount: Int) -> String {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: nil))
          if (el) {
            el.scrollIntoView({ block:'center', inline:'center' });
            return JSON.stringify({ ok:true, scrolledTo:'element', x:window.scrollX, y:window.scrollY });
          }
          var dir = \(literal(direction)); var amt = \(amount);
          var dx = 0, dy = 0;
          if (dir === 'down') dy = amt; else if (dir === 'up') dy = -amt;
          else if (dir === 'right') dx = amt; else if (dir === 'left') dx = -amt;
          window.scrollBy(dx, dy);
          return JSON.stringify({ ok:true, x:window.scrollX, y:window.scrollY });
        })()
        """
    }

    /// Inspect an element: computed style subset, bounding box, attributes, clipped outerHTML.
    static func inspect(ref: String?, selector: String?, text: String?) -> String {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: text))
          if (!el) return JSON.stringify({ ok:false, error:'element not found' });
          var r = el.getBoundingClientRect();
          var cs = window.getComputedStyle(el);
          var props = ['display','position','visibility','opacity','color','background-color',
            'font-size','font-weight','width','height','margin','padding','border',
            'z-index','overflow','flex-direction','justify-content','align-items'];
          var styles = {}; props.forEach(function(p){ styles[p] = cs.getPropertyValue(p); });
          var attrs = {}; for (var i=0;i<el.attributes.length;i++){ var a=el.attributes[i]; attrs[a.name]=a.value; }
          return JSON.stringify({ ok:true, tag: el.tagName.toLowerCase(),
            rect: { x:r.x, y:r.y, width:r.width, height:r.height, top:r.top, left:r.left },
            attributes: attrs, styles: styles,
            text: String(el.innerText || '').trim().slice(0,500),
            outerHTML: String(el.outerHTML || '').slice(0,4000) });
        })()
        """
    }

    /// Read/write web storage (localStorage/sessionStorage) and document.cookie.
    static func storage(area: String, action: String, key: String?, value: String?) -> String {
        """
        (function(){
          var area = \(literal(area)), action = \(literal(action));
          var key = \(literal(key ?? "")), value = \(literal(value ?? ""));
          if (area === 'cookie') {
            if (action === 'get' || action === 'all') return JSON.stringify({ ok:true, cookie: document.cookie });
            if (action === 'set') { document.cookie = key + '=' + value + '; path=/'; return JSON.stringify({ ok:true }); }
            if (action === 'remove') { document.cookie = key + '=; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT'; return JSON.stringify({ ok:true }); }
            return JSON.stringify({ ok:false, error:'cookie supports get/all/set/remove' });
          }
          var s = (area === 'session') ? sessionStorage : localStorage;
          if (action === 'get') return JSON.stringify({ ok:true, value: s.getItem(key) });
          if (action === 'set') { s.setItem(key, value); return JSON.stringify({ ok:true }); }
          if (action === 'remove') { s.removeItem(key); return JSON.stringify({ ok:true }); }
          if (action === 'clear') { s.clear(); return JSON.stringify({ ok:true }); }
          if (action === 'all') { var o={}; for (var i=0;i<s.length;i++){ var k=s.key(i); o[k]=s.getItem(k); } return JSON.stringify({ ok:true, items:o }); }
          return JSON.stringify({ ok:false, error:'unknown action (get/set/remove/clear/all)' });
        })()
        """
    }

    // MARK: - Computer-use (DOM-based, background-capable)

    /// Idempotent overlay: a cursor glyph that follows actions + a ripple at click points.
    /// Re-injected each action (cheap); the guard skips re-adding after the first time.
    private static let overlayJS = """
        if (!window.__smcpOv) {
          window.__smcpOv = true;
          var st = document.createElement('style');
          st.textContent = '@keyframes __smcpR{0%{transform:translate(-50%,-50%) scale(.25);opacity:.8}100%{transform:translate(-50%,-50%) scale(1.6);opacity:0}}';
          (document.head || document.documentElement).appendChild(st);
          var c = document.createElement('div'); c.id = '__smcpCur';
          c.style.cssText = 'position:fixed;left:-100px;top:-100px;z-index:2147483647;pointer-events:none;transition:left .1s,top .1s;width:0;height:0';
          c.innerHTML = '<svg width="22" height="22" viewBox="0 0 20 20" style="filter:drop-shadow(0 1px 2px rgba(0,0,0,.45))"><path d="M3 1l0 16 4.2-4.2 2.5 5.5 2.4-1-2.5-5.4 5.7 0z" fill="#7c5cff" stroke="#fff" stroke-width="1.2"/></svg>';
          (document.body || document.documentElement).appendChild(c);
          window.__smcpMove = function(x,y){ c.style.left=x+'px'; c.style.top=y+'px'; };
          window.__smcpRip = function(x,y){ var r=document.createElement('div'); r.style.cssText='position:fixed;left:'+x+'px;top:'+y+'px;width:36px;height:36px;border-radius:50%;background:rgba(124,92,255,.5);z-index:2147483646;pointer-events:none;animation:__smcpR .5s ease-out forwards'; (document.body||document.documentElement).appendChild(r); setTimeout(function(){r.remove();},520); };
        }
        """

    private static func modifierFields(_ modifiers: String?) -> String {
        let m = (modifiers ?? "").lowercased()
        let ctrl = m.contains("ctrl") || m.contains("control")
        let shift = m.contains("shift")
        let alt = m.contains("alt") || m.contains("opt")
        let meta = m.contains("cmd") || m.contains("command") || m.contains("meta")
        return "ctrlKey:\(ctrl),shiftKey:\(shift),altKey:\(alt),metaKey:\(meta)"
    }

    /// Synthetic mouse click(s) at a viewport coordinate via elementFromPoint + dispatched events.
    static func computerClick(x: Int, y: Int, button: Int, clicks: Int, modifiers: String?) -> String {
        """
        (function(){
          \(overlayJS)
          var x=\(x), y=\(y); window.__smcpMove(x,y); window.__smcpRip(x,y);
          var el = document.elementFromPoint(x,y);
          if (!el) return JSON.stringify({ ok:false, error:'no element at ('+x+','+y+')' });
          var o = { bubbles:true, cancelable:true, composed:true, view:window, clientX:x, clientY:y, button:\(button), \(modifierFields(modifiers)) };
          function fire(t){ try { el.dispatchEvent(t.charAt(0)==='p' ? new PointerEvent(t,o) : new MouseEvent(t,o)); } catch(e){ try{ el.dispatchEvent(new MouseEvent(t.replace('pointer','mouse'),o)); }catch(_){} } }
          fire('pointerdown'); fire('mousedown'); fire('pointerup'); fire('mouseup');
          if (\(button)===2) { fire('contextmenu'); }
          else { for (var i=0;i<\(max(1, clicks));i++) fire('click'); if (\(clicks)>=2) fire('dblclick'); }
          if (el.focus) { try { el.focus(); } catch(e){} }
          return JSON.stringify({ ok:true, tag:el.tagName.toLowerCase(), id:el.id||undefined, text:String(el.innerText||el.value||'').trim().slice(0,80) });
        })()
        """
    }

    static func computerHover(x: Int, y: Int) -> String {
        """
        (function(){
          \(overlayJS)
          var x=\(x), y=\(y); window.__smcpMove(x,y);
          var el = document.elementFromPoint(x,y);
          if (!el) return JSON.stringify({ ok:false, error:'no element at ('+x+','+y+')' });
          var o = { bubbles:true, cancelable:true, composed:true, view:window, clientX:x, clientY:y };
          ['pointerover','mouseover','pointermove','mousemove','mouseenter'].forEach(function(t){ try{ el.dispatchEvent(t.charAt(0)==='p'?new PointerEvent(t,o):new MouseEvent(t,o)); }catch(e){} });
          return JSON.stringify({ ok:true, tag:el.tagName.toLowerCase() });
        })()
        """
    }

    /// Type into the currently focused field (click a field first). Appends at the end.
    static func computerType(text: String) -> String {
        """
        (function(){
          var el = document.activeElement;
          if (!el || el === document.body) return JSON.stringify({ ok:false, error:'no focused field — click an input first' });
          var t = \(literal(text));
          if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
            var proto = (el instanceof HTMLTextAreaElement) ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var d = Object.getOwnPropertyDescriptor(proto,'value');
            var nv = (el.value||'') + t;
            if (d && d.set) d.set.call(el, nv); else el.value = nv;
            el.dispatchEvent(new Event('input',{bubbles:true}));
            el.dispatchEvent(new Event('change',{bubbles:true}));
          } else if (el.isContentEditable) {
            try { document.execCommand('insertText', false, t); } catch(e){ el.textContent = (el.textContent||'') + t; }
            el.dispatchEvent(new Event('input',{bubbles:true}));
          } else { return JSON.stringify({ ok:false, error:'focused element is not editable' }); }
          return JSON.stringify({ ok:true });
        })()
        """
    }

    /// Dispatch a key / combo to the focused element. Synthetic key events don't trigger most
    /// browser defaults, so Enter-to-submit is special-cased; complex shortcuts need real mode.
    static func computerKey(combo: String) -> String {
        """
        (function(){
          var el = document.activeElement || document.body;
          var parts = \(literal(combo)).split('+').map(function(s){ return s.trim().toLowerCase(); });
          var key = parts[parts.length-1];
          var map = {enter:'Enter','return':'Enter',tab:'Tab',escape:'Escape',esc:'Escape',backspace:'Backspace','delete':'Delete',space:' ',up:'ArrowUp',down:'ArrowDown',left:'ArrowLeft',right:'ArrowRight',home:'Home',end:'End',pageup:'PageUp',pagedown:'PageDown'};
          var k = map[key] || key;
          var o = { key:k, bubbles:true, cancelable:true, composed:true,
            ctrlKey: parts.indexOf('ctrl')>=0||parts.indexOf('control')>=0,
            shiftKey: parts.indexOf('shift')>=0,
            altKey: parts.indexOf('alt')>=0||parts.indexOf('opt')>=0,
            metaKey: parts.indexOf('cmd')>=0||parts.indexOf('command')>=0||parts.indexOf('meta')>=0 };
          el.dispatchEvent(new KeyboardEvent('keydown',o));
          el.dispatchEvent(new KeyboardEvent('keyup',o));
          if (k==='Enter' && !o.shiftKey && el.form) { if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit(); }
          return JSON.stringify({ ok:true, key:k });
        })()
        """
    }

    static func computerScroll(x: Int?, y: Int?, dx: Int, dy: Int) -> String {
        let elExpr = (x != nil && y != nil) ? "document.elementFromPoint(\(x!),\(y!))" : "null"
        return """
        (function(){
          var dx=\(dx), dy=\(dy);
          var el = \(elExpr);
          var sc = el;
          while (sc && sc !== document.body && sc !== document.documentElement) {
            var s = getComputedStyle(sc);
            if (/(auto|scroll)/.test(s.overflowY + ' ' + s.overflowX) && (sc.scrollHeight>sc.clientHeight || sc.scrollWidth>sc.clientWidth)) break;
            sc = sc.parentElement;
          }
          if (sc && sc !== document.body && sc !== document.documentElement) sc.scrollBy(dx,dy); else window.scrollBy(dx,dy);
          return JSON.stringify({ ok:true, x:window.scrollX, y:window.scrollY });
        })()
        """
    }

    /// Upload a file to a page WITHOUT the native picker: decode the driver-provided base64 into
    /// a File and either assign it to the target `<input type=file>` via a DataTransfer (the
    /// reliable path — `input.files` IS settable from a DataTransfer's FileList), or, if the
    /// target is a dropzone, dispatch a synthetic drag-drop carrying the file.
    static func uploadFile(ref: String?, selector: String?, base64: String, filename: String, mime: String)
        -> String
    {
        """
        (function(){
          \(resolver(ref: ref, selector: selector, text: nil))
          if (!el) return JSON.stringify({ ok:false, error:'element not found' });
          var bin = atob(\(literal(base64))), n = bin.length, bytes = new Uint8Array(n);
          for (var i=0;i<n;i++) bytes[i] = bin.charCodeAt(i);
          var file = new File([bytes], \(literal(filename)), { type: \(literal(mime)) });
          var dt = new DataTransfer(); dt.items.add(file);
          var input = (el.tagName === 'INPUT' && (el.type||'').toLowerCase() === 'file')
            ? el : (el.querySelector ? el.querySelector('input[type=file]') : null);
          if (input) {
            input.files = dt.files;
            input.dispatchEvent(new Event('input', { bubbles:true }));
            input.dispatchEvent(new Event('change', { bubbles:true }));
            return JSON.stringify({ ok:true, via:'input', name:file.name, size:file.size });
          }
          // Dropzone: synthesize a drag-drop carrying the file.
          var r = el.getBoundingClientRect();
          var base = { bubbles:true, cancelable:true, clientX:r.x+r.width/2, clientY:r.y+r.height/2 };
          ['dragenter','dragover','drop'].forEach(function(t){
            var ev;
            try { ev = new DragEvent(t, base); } catch(e){ ev = new Event(t, base); }
            try { Object.defineProperty(ev, 'dataTransfer', { value: dt }); } catch(e){}
            el.dispatchEvent(ev);
          });
          return JSON.stringify({ ok:true, via:'drop', name:file.name, size:file.size });
        })()
        """
    }

    static func computerDrag(x1: Int, y1: Int, x2: Int, y2: Int, modifiers: String?) -> String {
        """
        (function(){
          \(overlayJS)
          var x1=\(x1), y1=\(y1), x2=\(x2), y2=\(y2);
          var el = document.elementFromPoint(x1,y1);
          if (!el) return JSON.stringify({ ok:false, error:'no element at start' });
          window.__smcpMove(x1,y1); window.__smcpRip(x1,y1);
          function ev(t,x,y,tgt){ var o={bubbles:true,cancelable:true,composed:true,view:window,clientX:x,clientY:y,\(modifierFields(modifiers))}; (tgt||el).dispatchEvent(t.charAt(0)==='p'?new PointerEvent(t,o):new MouseEvent(t,o)); }
          ev('pointerdown',x1,y1); ev('mousedown',x1,y1);
          var steps=12; for (var i=1;i<=steps;i++){ var x=Math.round(x1+(x2-x1)*i/steps), y=Math.round(y1+(y2-y1)*i/steps); ev('pointermove',x,y); ev('mousemove',x,y); }
          var end = document.elementFromPoint(x2,y2) || el;
          window.__smcpMove(x2,y2); window.__smcpRip(x2,y2);
          ev('pointerup',x2,y2,end); ev('mouseup',x2,y2,end);
          return JSON.stringify({ ok:true });
        })()
        """
    }
}
