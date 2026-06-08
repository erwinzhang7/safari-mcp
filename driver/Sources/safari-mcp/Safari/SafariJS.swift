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
}
