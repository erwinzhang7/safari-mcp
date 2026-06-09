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
}
