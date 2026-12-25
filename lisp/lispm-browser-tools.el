;;; lispm-browser-tools.el --- LispM's agents inspect and drive LispM Browser  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ryan.K

;; Author: Ryan.K
;; URL: https://github.com/LispMachineLab/lispm-browser
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Tools for LispM Agent to inspect and drive the user's live LispM Browser
;; tabs.  Every tool returns structured S-expressions (valid Emacs Lisp data):
;;
;; - `browser_tabs', `browser_open', `browser_tab': tab & navigation control
;; - `browser_read': rendered text (paginated) and numbered interactive elements
;; - `browser_dom': query DOM elements as dom.el-style S-exp trees, element
;;   lists, text, attributes, bounding rects or outerHTML
;; - `browser_screenshot': capture a full viewport or specific DOM element
;;   as PNG via WKWebView.takeSnapshot, returning S-exp metadata + image
;; - `browser_act': click, fill, type, select, scroll, or press keys in DOM
;; - `browser_eval': evaluate JavaScript and return its value as S-exp
;; - `browser_places', `browser_bookmark', `browser_extensions': places & webext
;;
;; `lispm-browser.el' loads this file once `lispm-tools' is loaded.  Every
;; tool is deferred so agents discover them via `search_tools'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'lispm-tools)
(require 'lispm-browser)
(require 'lispm-browser-places)
(require 'lispm-browser-extensions)

(declare-function xwidget-at "xwidget" (pos))
(declare-function lispm-browser-extensions--address "lispm-browser-extensions" (xwidget))
(declare-function lispm-browser-webext-module-snapshot "lispm-browser-webext-module"
                  (address file status-file x y width height))

;;;; Conditions and configuration

(define-error 'lispm-browser-tools-error "LispM Browser tool error")
(define-error 'lispm-browser-tools-unavailable
              "LispM Browser is unavailable"
              'lispm-browser-tools-error)
(define-error 'lispm-browser-tools-no-tab
              "No matching browser tab"
              'lispm-browser-tools-error)
(define-error 'lispm-browser-tools-timeout
              "Browser script timed out"
              'lispm-browser-tools-error)

(defcustom lispm-browser-tools-script-timeout 15
  "Seconds to wait for a WebKit page script or snapshot before timing out."
  :type 'number
  :group 'lispm-browser)

(defconst lispm-browser-tools-default-max-chars 16000
  "Default maximum characters of page text returned by `browser_read'.")

;;;; Pure S-expression serialization and data builders

(defun lispm-browser-tools--sexp (value)
  "Serialize Lisp VALUE as a complete readable S-expression string."
  (let ((print-length nil)
        (print-level nil))
    (prin1-to-string value)))

(defun lispm-browser-tools--json-parse (raw)
  "Parse JSON string RAW into Lisp data (alists for objects, lists for arrays)."
  (json-parse-string raw
                     :object-type 'alist
                     :array-type 'list
                     :null-object nil
                     :false-object nil))

(defun lispm-browser-tools--require-available ()
  "Signal `lispm-browser-tools-unavailable' unless WebKit pages can run."
  (unless (lispm-browser-available-p)
    (signal 'lispm-browser-tools-unavailable
            (list (if (featurep 'xwidget-internal)
                      "WebKit pages require a graphical display"
                    "This Emacs was built without xwidgets")))))

(defun lispm-browser-tools--tab-match-p (buffer query)
  "Return non-nil when BUFFER's title or URL matches QUERY."
  (let ((needle (downcase query))
        (title (downcase (or (lispm-browser-title buffer) "")))
        (uri (downcase (or (lispm-browser-uri buffer) ""))))
    (or (string-search needle title)
        (string-search needle uri))))

(defun lispm-browser-tools-resolve-tab (&optional tab)
  "Resolve TAB to a live tab buffer, or signal `lispm-browser-tools-no-tab'.
TAB may be nil (shown tab, else first tab), a 1-based integer index,
a numeric string, or a title/URL substring."
  (let ((tabs (lispm-browser-tabs)))
    (unless tabs
      (signal 'lispm-browser-tools-no-tab
              '("No browser tab is open; open one with browser_open")))
    (cond
     ((null tab)
      (or (and (memq (lispm-browser-shown-buffer) tabs)
               (lispm-browser-shown-buffer))
          (car tabs)))
     ((integerp tab)
      (or (and (>= tab 1) (nth (1- tab) tabs))
          (signal 'lispm-browser-tools-no-tab
                  (list (format "Tab #%d does not exist (%d open)" tab (length tabs))))))
     ((and (stringp tab) (string-match-p "\\`[0-9]+\\'" (string-trim tab)))
      (lispm-browser-tools-resolve-tab (string-to-number (string-trim tab))))
     ((and (stringp tab) (not (string-empty-p (string-trim tab))))
      (or (seq-find (lambda (buf)
                      (lispm-browser-tools--tab-match-p buf (string-trim tab)))
                    tabs)
          (signal 'lispm-browser-tools-no-tab
                  (list (format "No open tab matches %S" tab)))))
     (t
      (signal 'lispm-browser-tools-no-tab
              (list (format "Invalid tab specifier: %S" tab)))))))

(defun lispm-browser-tools-tabs-sexp ()
  "Return an S-expression plist describing all open `lispm-browser' tabs."
  (let* ((tabs (lispm-browser-tabs))
         (shown (lispm-browser-shown-buffer))
         (nav (lispm-browser-navigation-state))
         (shown-idx nil)
         (entries
          (cl-loop for buf in tabs
                   for idx from 1
                   for active = (eq buf shown)
                   when active do (setq shown-idx idx)
                   collect (list :index idx
                                 :active active
                                 :title (or (lispm-browser-title buf) "")
                                 :url (or (lispm-browser-uri buf) "")))))
    (list :available (and (lispm-browser-available-p) t)
          :count (length entries)
          :shown shown-idx
          :navigation nav
          :tabs entries)))

(defun lispm-browser-tools-places-sexp (kind &optional query limit)
  "Return an S-expression plist of history and/or bookmarks matching QUERY.
KIND is \"history\", \"bookmarks\", or \"both\"; LIMIT caps each list."
  (let* ((max-items (max 1 (or limit 30)))
         (needle (and (stringp query) (not (string-empty-p (string-trim query)))
                      (downcase (string-trim query))))
         (result (list :ok t :kind (intern kind))))
    (when (member kind '("bookmarks" "both"))
      (let* ((all (lispm-browser-bookmarks))
             (matched (if needle
                          (seq-filter (lambda (bm)
                                        (or (string-search needle (downcase (or (car bm) "")))
                                            (string-search needle (downcase (or (cdr bm) "")))))
                                      all)
                        all))
             (shown (mapcar (lambda (bm) (list :name (car bm) :url (cdr bm)))
                            (seq-take matched max-items))))
        (setq result (plist-put result :bookmarks shown)
              result (plist-put result :bookmarks-total (length matched)))))
    (when (member kind '("history" "both"))
      (let* ((all (lispm-browser-history))
             (matched (if needle
                          (seq-filter (lambda (entry)
                                        (or (string-search needle (downcase (or (nth 0 entry) "")))
                                            (string-search needle (downcase (or (nth 1 entry) "")))))
                                      all)
                        all))
             (shown (mapcar (lambda (entry)
                              (list :url (nth 0 entry)
                                    :title (or (nth 1 entry) (nth 0 entry))
                                    :visits (or (nth 3 entry) 1)))
                            (seq-take matched max-items))))
        (setq result (plist-put result :history shown)
              result (plist-put result :history-total (length matched)))))
    result))

(defun lispm-browser-tools--rect-sexp (rect)
  "Convert a parsed JSON RECT alist into a plist (:x :y :width :height)."
  (when rect
    (list :x (or (alist-get 'x rect) 0)
          :y (or (alist-get 'y rect) 0)
          :width (or (alist-get 'width rect) 0)
          :height (or (alist-get 'height rect) 0))))

(defun lispm-browser-tools-dom-node-sexp (node)
  "Convert a parsed JSON DOM NODE into a `dom.el'-style S-expression.
Strings stay strings; element alists become
`(TAG ((ATTR . VAL) ...) CHILDREN...)'."
  (cond
   ((stringp node) node)
   ((consp node)
    (let* ((tag (intern (downcase (or (alist-get 'tag node) "div"))))
           (attrs (alist-get 'attrs node))
           (children (mapcar #'lispm-browser-tools-dom-node-sexp
                             (alist-get 'children node))))
      (cons tag (cons attrs children))))
   (t nil)))

(defun lispm-browser-tools-snapshot-sexp (raw &optional start max-chars include-links)
  "Parse RAW JSON page snapshot into a structured S-expression plist.
START is the 0-based text offset, MAX-CHARS caps text length, and
INCLUDE-LINKS controls whether interactive elements are included."
  (let* ((data (lispm-browser-tools--json-parse raw))
         (title (or (alist-get 'title data) ""))
         (url (or (alist-get 'url data) ""))
         (text (or (alist-get 'text data) ""))
         (offset (max 0 (or start 0)))
         (limit (max 200 (or max-chars lispm-browser-tools-default-max-chars)))
         (total (length text))
         (end (min total (+ offset limit)))
         (chunk (if (< offset total) (substring text offset end) ""))
         (elements
          (when include-links
            (mapcar
             (lambda (item)
               (let ((entry (list :id (alist-get 'id item)
                                  :kind (intern (or (alist-get 'kind item) "button"))
                                  :tag (intern (downcase (or (alist-get 'tag item) "div")))
                                  :label (or (alist-get 'label item) ""))))
                 (when-let* ((val (alist-get 'value item))
                             ((not (string-empty-p val))))
                   (setq entry (append entry (list :value val))))
                 (when-let* ((href (alist-get 'href item))
                             ((not (string-empty-p href))))
                   (setq entry (append entry (list :href href))))
                 (when-let* ((rect (lispm-browser-tools--rect-sexp (alist-get 'rect item))))
                   (setq entry (append entry (list :rect rect))))
                 entry))
             (alist-get 'elements data)))))
    (list :ok t
          :title title
          :url url
          :text (list :start offset :end end :total total :content chunk)
          :elements elements)))

(defun lispm-browser-tools-dom-sexp (raw)
  "Parse RAW JSON result from `browser_dom' into an S-expression plist."
  (let* ((data (lispm-browser-tools--json-parse raw))
         (ok (eq (alist-get 'ok data) t))
         (mode (intern (or (alist-get 'mode data) "sexp"))))
    (if (not ok)
        (list :ok nil :error (or (alist-get 'error data) "DOM query failed"))
      (let ((base (list :ok t
                        :mode mode
                        :selector (or (alist-get 'selector data) "")
                        :title (or (alist-get 'title data) "")
                        :url (or (alist-get 'url data) "")
                        :count (or (alist-get 'count data) 0))))
        (pcase mode
          ('sexp
           (append base (list :dom (lispm-browser-tools-dom-node-sexp
                                    (alist-get 'tree data)))))
          ('text
           (append base (list :texts (alist-get 'texts data))))
          ('html
           (append base (list :html (alist-get 'html data))))
          ('rect
           (append base
                   (list :rects
                         (mapcar (lambda (item)
                                   (list :index (alist-get 'index item)
                                         :tag (intern (downcase (or (alist-get 'tag item) "div")))
                                         :visible (and (alist-get 'visible item) t)
                                         :rect (lispm-browser-tools--rect-sexp
                                                (alist-get 'rect item))))
                                 (alist-get 'items data)))))
          (_
           (append base
                   (list :elements
                         (mapcar (lambda (item)
                                   (list :index (alist-get 'index item)
                                         :tag (intern (downcase (or (alist-get 'tag item) "div")))
                                         :id (alist-get 'id item)
                                         :classes (alist-get 'classes item)
                                         :text (or (alist-get 'text item) "")
                                         :attrs (alist-get 'attrs item)
                                         :props (alist-get 'props item)
                                         :visible (and (alist-get 'visible item) t)
                                         :rect (lispm-browser-tools--rect-sexp
                                                (alist-get 'rect item))))
                                 (alist-get 'items data))))))))))

;;;; JavaScript bridges (always returning a JSON string for macOS WebKit)

(defconst lispm-browser-tools--snapshot-js
  "(function () {
  var CLICKABLE = 'a[href], button, input:not([type=hidden]), textarea, select, summary, ' +
    '[role=button], [role=link], [role=checkbox], [role=radio], [role=tab], [role=menuitem], ' +
    '[contenteditable=\"\"], [contenteditable=true]';
  var FIELD = /^(text|search|email|url|tel|password|number|date|datetime-local|month|week|time|)$/;
  var els = [];
  var items = [];
  document.querySelectorAll(CLICKABLE).forEach(function (el) {
    if (el.disabled) return;
    var r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) return;
    var st = getComputedStyle(el);
    if (st.visibility === 'hidden' || st.display === 'none' || +st.opacity === 0) return;
    var tag = el.tagName;
    var isPw = tag === 'INPUT' && (el.getAttribute('type') || '').toLowerCase() === 'password';
    var kind = (tag === 'TEXTAREA' || el.isContentEditable) ? 'field'
      : (tag === 'INPUT' && FIELD.test((el.getAttribute('type') || '').toLowerCase())) ? 'field'
      : (tag === 'SELECT') ? 'select'
      : (tag === 'A' && el.href) ? 'link' : 'button';
    var label = (el.getAttribute('aria-label') || el.getAttribute('placeholder') ||
      el.innerText || (isPw ? '' : el.value) || el.title || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
    els.push(el);
    items.push({
      id: els.length,
      kind: kind,
      tag: tag.toLowerCase(),
      label: label,
      href: kind === 'link' ? (el.href || '') : '',
      value: isPw ? (el.value ? '[REDACTED]' : '')
        : ((kind === 'field' || kind === 'select') ? String(el.value || '').slice(0, 80) : ''),
      rect: {x: Math.round(r.left), y: Math.round(r.top),
             width: Math.round(r.width), height: Math.round(r.height)}
    });
  });
  window.__lmb_els = els;
  var text = (document.body ? (document.body.innerText || '') : '').replace(/\\n{3,}/g, '\\n\\n').trim();
  return JSON.stringify({
    ok: true,
    title: document.title || '',
    url: location.href || '',
    text: text,
    elements: items.slice(0, 120)
  });
})()"
  "JavaScript capturing readable text and numbered interactive elements.")

(defun lispm-browser-tools--dom-script (selector mode depth limit max-chars)
  "Build JavaScript inspecting DOM elements matching SELECTOR in MODE."
  (let ((payload (json-serialize
                  (list (cons 'selector (or selector "body"))
                        (cons 'mode (or mode "sexp"))
                        (cons 'depth (max 1 (or depth 5)))
                        (cons 'limit (max 1 (or limit (if (equal (or mode "sexp") "sexp") 150 20))))
                        (cons 'maxChars (max 200 (or max-chars 16000)))))))
    (format "(function (cfg) {
  function resolveAll(sel) {
    if (!sel) return document.body ? [document.body] : [];
    if (/^[0-9]+$/.test(sel)) {
      var arr = window.__lmb_els || [];
      var hit = arr[parseInt(sel, 10) - 1];
      return (hit && hit.isConnected) ? [hit] : [];
    }
    return Array.from(document.querySelectorAll(sel));
  }
  function rectOf(el) {
    var r = el.getBoundingClientRect();
    return {x: Math.round(r.left), y: Math.round(r.top),
            width: Math.round(r.width), height: Math.round(r.height)};
  }
  function visibleOf(el) {
    var r = el.getBoundingClientRect();
    var st = getComputedStyle(el);
    return r.width >= 1 && r.height >= 1 && st.display !== 'none' &&
      st.visibility !== 'hidden' && +st.opacity > 0;
  }
  function isPassword(el) {
    return el && el.tagName === 'INPUT' &&
      (el.getAttribute('type') || '').toLowerCase() === 'password';
  }
  function attrsOf(el, compact) {
    var keep = {id:1, class:1, href:1, src:1, name:1, type:1, role:1, title:1,
                placeholder:1, value:1, 'aria-label':1, 'data-testid':1};
    var pw = isPassword(el);
    var out = {};
    for (var i = 0; i < el.attributes.length; i++) {
      var a = el.attributes[i];
      if (!compact || keep[a.name]) {
        out[a.name] = (pw && a.name.toLowerCase() === 'value')
          ? (a.value ? '[REDACTED]' : '')
          : String(a.value).slice(0, 200);
      }
    }
    return out;
  }
  try {
    var els = resolveAll(cfg.selector);
    if (!els.length) {
      return JSON.stringify({ok: false, error: 'No DOM element matched: ' + cfg.selector});
    }
    var base = {ok: true, mode: cfg.mode, selector: cfg.selector,
                title: document.title || '', url: location.href || '', count: els.length};
    if (cfg.mode === 'sexp') {
      var budget = cfg.limit;
      var skip = {SCRIPT:1, STYLE:1, NOSCRIPT:1, TEMPLATE:1};
      function walk(node, d) {
        if (budget <= 0) return null;
        if (node.nodeType === 3) {
          var s = (node.nodeValue || '').replace(/\\s+/g, ' ').trim();
          return s ? s.slice(0, 200) : null;
        }
        if (node.nodeType !== 1 || skip[node.tagName]) return null;
        budget--;
        var children = [];
        if (d < cfg.depth) {
          for (var i = 0; i < node.childNodes.length && budget > 0; i++) {
            var c = walk(node.childNodes[i], d + 1);
            if (c !== null) children.push(c);
          }
        }
        return {tag: node.tagName.toLowerCase(), attrs: attrsOf(node, true), children: children};
      }
      base.tree = walk(els[0], 0);
      return JSON.stringify(base);
    }
    var slice = els.slice(0, cfg.limit);
    if (cfg.mode === 'text') {
      base.texts = slice.map(function (el) {
        return (el.innerText || el.textContent || '').replace(/\\n{3,}/g, '\\n\\n').trim().slice(0, cfg.maxChars);
      });
      return JSON.stringify(base);
    }
    if (cfg.mode === 'html') {
      base.html = slice.map(function (el) {
        var clone = el.cloneNode(true);
        if (isPassword(clone) && clone.hasAttribute('value') && clone.getAttribute('value')) {
          clone.setAttribute('value', '[REDACTED]');
        }
        clone.querySelectorAll('input').forEach(function (inp) {
          if (isPassword(inp) && inp.hasAttribute('value') && inp.getAttribute('value')) {
            inp.setAttribute('value', '[REDACTED]');
          }
        });
        return clone.outerHTML || '';
      }).join('\\n').slice(0, cfg.maxChars);
      return JSON.stringify(base);
    }
    if (cfg.mode === 'rect') {
      base.items = slice.map(function (el, i) {
        return {index: i + 1, tag: el.tagName.toLowerCase(), visible: visibleOf(el), rect: rectOf(el)};
      });
      return JSON.stringify(base);
    }
    base.items = slice.map(function (el, i) {
      var props = {};
      var pw = isPassword(el);
      if ('value' in el && el.value !== undefined) {
        props.value = pw ? (el.value ? '[REDACTED]' : '') : String(el.value).slice(0, 200);
      }
      if ('checked' in el) props.checked = !!el.checked;
      if ('disabled' in el) props.disabled = !!el.disabled;
      if (el.href) props.href = String(el.href);
      if (el.src) props.src = String(el.src);
      return {
        index: i + 1,
        tag: el.tagName.toLowerCase(),
        id: el.id || null,
        classes: Array.from(el.classList || []),
        text: (el.innerText || el.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 240),
        attrs: attrsOf(el, false),
        props: props,
        visible: visibleOf(el),
        rect: rectOf(el)
      };
    });
    return JSON.stringify(base);
  } catch (err) {
    return JSON.stringify({ok: false, error: String(err && err.message ? err.message : err)});
  }
})(%s)" payload)))

(defun lispm-browser-tools--element-rect-script (selector)
  "Build JavaScript scrolling SELECTOR into view and returning its rect."
  (let ((payload (json-serialize (list (cons 'selector selector)))))
    (format "(function (cfg) {
  try {
    var sel = cfg.selector;
    var el = /^[0-9]+$/.test(sel)
      ? ((window.__lmb_els || [])[parseInt(sel, 10) - 1] || null)
      : document.querySelector(sel);
    if (!el || !el.isConnected) {
      return JSON.stringify({ok: false, error: 'No connected DOM element matched: ' + sel + ' (call browser_read again if using an element number)'});
    }
    el.scrollIntoView({block: 'center', inline: 'nearest'});
    var r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) {
      return JSON.stringify({ok: false, error: 'Matched element has zero size: ' + sel});
    }
    return JSON.stringify({
      ok: true,
      title: document.title || '',
      url: location.href || '',
      tag: el.tagName.toLowerCase(),
      rect: {x: r.left, y: r.top, width: r.width, height: r.height}
    });
  } catch (err) {
    return JSON.stringify({ok: false, error: String(err && err.message ? err.message : err)});
  }
})(%s)" payload)))

(defun lispm-browser-tools--eval-wrapper (script)
  "Wrap JavaScript SCRIPT so it compiles before running and executes once."
  (let ((encoded (json-serialize script)))
    (format "(function (code) {
  var fn;
  try {
    fn = new Function('return (' + code + '\\n);');
  } catch (e1) {
    try {
      fn = new Function(code);
    } catch (e2) {
      return JSON.stringify({ok: false, error: String(e2 && e2.message ? e2.message : e2)});
    }
  }
  try {
    var val = fn();
    if (val === undefined) return JSON.stringify({ok: true, value: null});
    try {
      return JSON.stringify({ok: true, value: val});
    } catch (serErr) {
      return JSON.stringify({ok: false, error: 'Result is not JSON-serializable: ' + String(serErr && serErr.message ? serErr.message : serErr)});
    }
  } catch (runErr) {
    return JSON.stringify({ok: false, error: String(runErr && runErr.message ? runErr.message : runErr)});
  }
})(%s)" encoded)))

(defun lispm-browser-tools--act-script (action target value)
  "Build JavaScript performing ACTION on TARGET with VALUE."
  (let ((payload (json-serialize
                  (list (cons 'action action)
                        (cons 'target (or target ""))
                        (cons 'value (or value ""))))))
    (format "(function (cfg) {
  function resolve(t) {
    if (!t) return {el: null, stale: false};
    if (/^[0-9]+$/.test(t)) {
      var arr = window.__lmb_els || [];
      var hit = arr[parseInt(t, 10) - 1] || null;
      if (!hit) return {el: null, stale: false};
      if (!hit.isConnected) return {el: null, stale: true};
      return {el: hit, stale: false};
    }
    try { return {el: document.querySelector(t), stale: false}; } catch (e) { return {el: null, stale: false}; }
  }
  try {
    var a = cfg.action, t = cfg.target, v = cfg.value;
    var hasTarget = typeof t === 'string' && t.trim().length > 0;
    var res = hasTarget ? resolve(t.trim()) : {el: null, stale: false};
    if (res.stale) {
      return JSON.stringify({ok: false, error: 'Stale element #' + t.trim() + ' (detached from DOM); call browser_read again'});
    }
    var el = res.el;
    if (hasTarget && !el) {
      return JSON.stringify({ok: false, error: 'Target not found: ' + t});
    }
    if (a === 'scroll') {
      var scroller = el || document.scrollingElement || document.documentElement;
      if (v === 'top') scroller.scrollTop = 0;
      else if (v === 'bottom') scroller.scrollTop = scroller.scrollHeight;
      else if (v === 'up') scroller.scrollBy(0, -Math.round(innerHeight * 0.8));
      else if (v === 'down' || !v) scroller.scrollBy(0, Math.round(innerHeight * 0.8));
      else scroller.scrollBy(0, parseInt(v, 10) || 400);
      return JSON.stringify({ok: true, note: 'Scrolled ' + (v || 'down'), url: location.href, title: document.title});
    }
    if (!el && a !== 'press') {
      return JSON.stringify({ok: false, error: 'Target is required for action: ' + a});
    }
    if (el) el.scrollIntoView({block: 'nearest', inline: 'nearest'});
    if (a === 'click') {
      el.focus && el.focus();
      el.click();
      return JSON.stringify({ok: true, note: 'Clicked ' + t, url: location.href, title: document.title});
    }
    if (a === 'fill' || a === 'type') {
      el.focus();
      if (el.isContentEditable) {
        el.textContent = (a === 'fill') ? v : (el.textContent + v);
      } else {
        el.value = (a === 'fill') ? v : (String(el.value || '') + v);
      }
      el.dispatchEvent(new Event('input', {bubbles: true}));
      el.dispatchEvent(new Event('change', {bubbles: true}));
      return JSON.stringify({ok: true, note: (a === 'fill' ? 'Filled ' : 'Typed into ') + t, url: location.href, title: document.title});
    }
    if (a === 'select') {
      var opts = Array.from(el.options || []);
      var opt = opts.find(function (o) { return o.value === v || o.text.trim() === v; });
      if (!opt) return JSON.stringify({ok: false, error: 'Option not found: ' + v});
      el.value = opt.value;
      el.dispatchEvent(new Event('change', {bubbles: true}));
      return JSON.stringify({ok: true, note: 'Selected ' + opt.text.trim(), url: location.href, title: document.title});
    }
    if (a === 'press') {
      var active = el || document.activeElement || document.body;
      var key = v || 'Enter';
      var notCanceled = active.dispatchEvent(new KeyboardEvent('keydown', {key: key, bubbles: true, cancelable: true}));
      active.dispatchEvent(new KeyboardEvent('keyup', {key: key, bubbles: true}));
      if (key === 'Enter' && notCanceled && active.tagName === 'INPUT' && active.form) {
        if (active.form.requestSubmit) active.form.requestSubmit();
        else active.form.submit();
      }
      return JSON.stringify({ok: true, note: 'Pressed ' + key, url: location.href, title: document.title});
    }
    return JSON.stringify({ok: false, error: 'Unknown action: ' + a});
  } catch (err) {
    return JSON.stringify({ok: false, error: String(err && err.message ? err.message : err)});
  }
})(%s)" payload)))

;;;; Async WebKit script and native snapshot boundaries

(defun lispm-browser-tools--run-in-tab (tab script callback)
  "Run JavaScript SCRIPT in TAB's WebKit view; call CALLBACK with (RESULT ERROR-P)."
  (let* ((buf (lispm-browser-tools-resolve-tab tab))
         (xwidget (with-current-buffer buf (xwidget-at (point-min)))))
    (unless xwidget
      (signal 'lispm-browser-tools-no-tab
              (list (format "Tab %s has no WebKit view" (buffer-name buf)))))
    (let ((settled nil)
          (timer nil))
      (setq timer
            (run-at-time
             lispm-browser-tools-script-timeout nil
             (lambda ()
               (unless settled
                 (setq settled t)
                 (funcall callback
                          (lispm-browser-tools--sexp
                           (list :ok nil
                                 :error (format "Timed out after %ss waiting for page script"
                                                lispm-browser-tools-script-timeout)))
                          t)))))
      (lispm-browser-run-script
       xwidget script
       (lambda (value)
         (unless settled
           (setq settled t)
           (when (timerp timer) (cancel-timer timer))
           (funcall callback value nil)))))))

(defun lispm-browser-tools--snapshot-file (&optional path)
  "Return a resolved local PNG file path for a browser screenshot.
Explicit PATH is resolved with `lispm-tools-file' so it matches `:targets'."
  (if (and (stringp path) (not (string-empty-p (string-trim path))))
      (lispm-tools-file (string-trim path))
    (make-temp-file "lispm-browser-shot-" nil ".png")))

(defun lispm-browser-tools--capture-view (xwidget file rect meta done)
  "Capture XWIDGET to FILE (cropping to RECT when non-nil) and call DONE.
Stages PNG in a unique temp file so a timed-out native callback can never
overwrite FILE later.  META is a plist merged into the S-exp response."
  (let ((address (lispm-browser-extensions--address xwidget)))
    (cond
     ((file-remote-p file)
      (funcall done (lispm-browser-tools--sexp
                     (list :ok nil :error (format "Remote screenshot path is not supported: %s" file)))
               t))
     ((file-directory-p file)
      (funcall done (lispm-browser-tools--sexp
                     (list :ok nil :error (format "Destination path is a directory: %s" file)))
               t))
     ((not address)
      (funcall done (lispm-browser-tools--sexp
                     '(:ok nil :error "Could not read WebKit view address"))
               t))
     ((not (lispm-browser-extensions-supported-p))
      (funcall done (lispm-browser-tools--sexp
                     '(:ok nil :error "Native WKWebView snapshot is supported only on macOS 15.4+"))
               t))
     (t
      (let* ((staged-file (make-temp-file "lispm-browser-shot-stage-" nil ".png"))
             (status-file (make-temp-file "lispm-browser-shot-status-"))
             (settled nil)
             (poll-timer nil)
             (timeout-timer nil)
             (finish
              (lambda (result &optional err)
                (unless settled
                  (setq settled t)
                  (when (timerp poll-timer) (cancel-timer poll-timer))
                  (when (timerp timeout-timer) (cancel-timer timeout-timer))
                  (ignore-errors (delete-file status-file))
                  (when err (ignore-errors (delete-file staged-file)))
                  (funcall done result err)))))
        (ignore-errors (delete-file staged-file))
        (ignore-errors (delete-file status-file))
        (setq timeout-timer
              (run-at-time
               lispm-browser-tools-script-timeout nil
               (lambda ()
                 (funcall finish
                          (lispm-browser-tools--sexp
                           '(:ok nil :error "Timed out waiting for WKWebView snapshot"))
                          t))))
        (lispm-browser-extensions-with-module
         (lambda ()
           (unless settled
             (if (not (fboundp 'lispm-browser-webext-module-snapshot))
                 (funcall finish
                          (lispm-browser-tools--sexp
                           '(:ok nil :error "Native snapshot requires rebuilt lispm-browser-webext module"))
                          t)
               (let* ((x (float (or (plist-get rect :x) 0)))
                      (y (float (or (plist-get rect :y) 0)))
                      (w (float (or (plist-get rect :width) 0)))
                      (h (float (or (plist-get rect :height) 0)))
                      (started (lispm-browser-webext-module-snapshot
                                address staged-file status-file x y w h)))
                 (if (not started)
                     (funcall finish
                              (lispm-browser-tools--sexp
                               '(:ok nil :error "Live WKWebView not found for tab"))
                              t)
                   (setq poll-timer
                         (run-at-time
                          0.05 0.05
                          (lambda ()
                            (when (and (not settled) (file-exists-p status-file))
                              (let ((status (with-temp-buffer
                                              (insert-file-contents status-file)
                                              (string-trim (buffer-string)))))
                                (if (equal status "OK")
                                    (condition-case move-err
                                        (progn
                                          (when (file-directory-p file)
                                            (error "Destination path is a directory: %s" file))
                                          (make-directory (file-name-directory file) t)
                                          (rename-file staged-file file t)
                                          (funcall finish
                                                   (lispm-tool-result
                                                    (lispm-browser-tools--sexp
                                                     (append (list :ok t :file file) meta))
                                                    (list file))))
                                      (error
                                       (funcall finish
                                                (lispm-browser-tools--sexp
                                                 (list :ok nil :error (error-message-string move-err)))
                                                t)))
                                  (funcall finish
                                           (lispm-browser-tools--sexp
                                            (list :ok nil
                                                  :error (string-remove-prefix "ERROR: " status)))
                                           t))))))))))))))))))

;;;; Tools

(lispm-deftool browser_tabs ()
  "List all open tabs in LispM Browser as an S-expression plist (:available :count :shown :navigation :tabs)."
  :deferred t
  :keywords '("browser" "tabs" "webkit" "url" "lispm-browser" "sexp")
  (lispm-browser-tools--sexp (lispm-browser-tools-tabs-sexp)))

(lispm-deftool browser_open ((url string "URL, search query, or local file path (/... or ~/...) to open.")
                             (new_tab boolean "When true, open in a new tab instead of the current tab." :optional t))
  "Open a URL, search query or local file (PDF, HTML, image) in LispM Browser.  Returns an S-expression."
  :permission web
  :deferred t
  :keywords '("browser" "open" "url" "navigate" "file" "pdf" "webkit")
  (lispm-browser-tools--require-available)
  (let ((resolved (lispm-browser-input-url url))
        (in-new (and new_tab (not (eq new_tab :false)))))
    (lispm-browser-open-url resolved in-new)
    (lispm-browser-tools--sexp
     (list :ok t :url resolved :new-tab (and in-new t)))))

(defun lispm-browser-tools--ensure-window ()
  "Ensure a live browser window is visible, restoring it if needed.
Signal `lispm-browser-tools-no-tab' if no browser window can be shown."
  (or (lispm-browser-window)
      (progn
        (lispm-browser-show)
        (lispm-browser-window))
      (signal 'lispm-browser-tools-no-tab
              '("Browser window is not visible and could not be restored"))))

(lispm-deftool browser_tab ((action string "Tab or navigation action to perform."
                                    :enum ("select" "close" "next" "previous"
                                           "back" "forward" "reload" "stop" "home"))
                            (tab string "Optional 1-based tab index or title/URL substring (for select or close)."
                                 :optional t))
  "Switch, close or navigate tabs in LispM Browser.  Returns an S-expression."
  :permission web
  :class (lambda (action _tab)
           (if (member action '("select" "next" "previous")) 'read 'web))
  :deferred t
  :keywords '("browser" "tab" "select" "close" "back" "forward" "reload" "navigate")
  (lispm-browser-tools--sexp
   (pcase action
     ("select"
      (let ((buf (lispm-browser-tools-resolve-tab tab)))
        (lispm-browser-tools--ensure-window)
        (lispm-browser-select-tab buf)
        (if (eq (lispm-browser-shown-buffer) buf)
            (list :ok t :action 'select
                  :tab (list :title (or (lispm-browser-title buf) "")
                             :url (or (lispm-browser-uri buf) "")))
          (error "Could not select tab %s" (lispm-browser-title buf)))))
     ("close"
      (let* ((buf (lispm-browser-tools-resolve-tab tab))
             (title (or (lispm-browser-title buf) ""))
             (url (or (lispm-browser-uri buf) "")))
        (lispm-browser-close-tab buf)
        (list :ok t :action 'close :closed (list :title title :url url))))
     ("next"
      (lispm-browser-tools--ensure-window)
      (lispm-browser-next-tab)
      (append '(:ok t :action next) (lispm-browser-tools-tabs-sexp)))
     ("previous"
      (lispm-browser-tools--ensure-window)
      (lispm-browser-previous-tab)
      (append '(:ok t :action previous) (lispm-browser-tools-tabs-sexp)))
     ("back" (lispm-browser-tools--ensure-window) (lispm-browser-back) '(:ok t :action back))
     ("forward" (lispm-browser-tools--ensure-window) (lispm-browser-forward) '(:ok t :action forward))
     ("reload" (lispm-browser-tools--ensure-window) (lispm-browser-reload) '(:ok t :action reload))
     ("stop" (lispm-browser-tools--ensure-window) (lispm-browser-stop) '(:ok t :action stop))
     ("home"
      (lispm-browser-tools--ensure-window)
      (lispm-browser-home)
      (list :ok t :action 'home :url lispm-browser-home-url))
     (_ (error "Unknown browser_tab action: %s" action)))))

(lispm-deftool browser_read ((tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                  :optional t)
                             (start integer "Optional 0-based character offset for paginating long pages."
                                    :optional t)
                             (max_chars integer "Maximum characters of page text to return (default 16000)."
                                        :optional t)
                             (text_only boolean "When true, omit interactive elements and return only page text."
                                        :optional t))
  "Read the live rendered page in a LispM Browser tab as an S-expression: (:ok :title :url :text :elements)."
  :permission read
  :deferred t
  :async t
  :keywords '("browser" "read" "dom" "page" "text" "links" "inspect" "webkit" "sexp")
  (let ((want-links (not text_only)))
    (lispm-browser-tools--run-in-tab
     tab lispm-browser-tools--snapshot-js
     (lambda (result err)
       (if err
           (funcall done result t)
         (condition-case parse-err
             (funcall done (lispm-browser-tools--sexp
                            (lispm-browser-tools-snapshot-sexp
                             (format "%s" result) start max_chars want-links)))
           (error (funcall done (lispm-browser-tools--sexp
                                 (list :ok nil :error (error-message-string parse-err)))
                           t))))))))

(lispm-deftool browser_dom ((selector string "CSS selector (default \"body\") or element number from `browser_read' (e.g. \"3\")."
                                      :optional t)
                            (mode string "Inspection mode: sexp (dom.el-style tree), query (element details), text, attrs, rect or html."
                                  :enum ("sexp" "query" "text" "attrs" "rect" "html")
                                  :optional t)
                            (depth integer "Max tree depth when mode is sexp (default 5)."
                                   :optional t)
                            (limit integer "Max matched elements (default 20) or max tree nodes for sexp (default 150)."
                                   :optional t)
                            (max_chars integer "Max characters for text/html modes (default 16000)."
                                       :optional t)
                            (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                 :optional t))
  "Inspect specific DOM element(s) in a live LispM Browser tab as S-expressions (dom.el tree, element list, text, attributes, bounding rect or HTML)."
  :permission read
  :deferred t
  :async t
  :keywords '("browser" "dom" "selector" "element" "tree" "sexp" "text" "html" "rect" "attrs")
  (lispm-browser-tools--run-in-tab
   tab (lispm-browser-tools--dom-script selector mode depth limit max_chars)
   (lambda (result err)
     (if err
         (funcall done result t)
       (condition-case parse-err
           (let ((sexp (lispm-browser-tools-dom-sexp (format "%s" result))))
             (funcall done (lispm-browser-tools--sexp sexp) (not (plist-get sexp :ok))))
         (error (funcall done (lispm-browser-tools--sexp
                               (list :ok nil :error (error-message-string parse-err)))
                         t)))))))

(lispm-deftool browser_screenshot ((selector string "Optional CSS selector or element number from `browser_read' to screenshot a specific DOM element; omit for full viewport."
                                             :optional t)
                                   (path string "Optional output PNG path; defaults to a temporary file."
                                         :optional t)
                                   (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                        :optional t))
  "Capture a PNG screenshot of a LispM Browser tab's full viewport or a specific DOM element (macOS WKWebView).  Returns S-expression metadata and attaches the image so you see it."
  :permission write
  :class (lambda (_selector path _tab)
           (if (and (stringp path) (not (string-empty-p (string-trim path))))
               'write
             'read))
  :targets (lambda (_selector path _tab)
             (when (and (stringp path) (not (string-empty-p (string-trim path))))
               (list (lispm-tools-file (string-trim path)))))
  :deferred t
  :async t
  :keywords '("browser" "screenshot" "snapshot" "image" "dom" "element" "visual" "webkit")
  (let* ((buf (lispm-browser-tools-resolve-tab tab))
         (xwidget (with-current-buffer buf (xwidget-at (point-min))))
         (file (lispm-browser-tools--snapshot-file path))
         (sel (and (stringp selector) (not (string-empty-p (string-trim selector)))
                   (string-trim selector))))
    (cond
     ((not xwidget)
      (funcall done (lispm-browser-tools--sexp
                     (list :ok nil :error (format "Tab %s has no WebKit view" (buffer-name buf))))
               t))
     ((null sel)
      (lispm-browser-tools--capture-view
       xwidget file nil
       (list :scope 'viewport
             :title (or (lispm-browser-title buf) "")
             :url (or (lispm-browser-uri buf) ""))
       done))
     (t
      (lispm-browser-tools--run-in-tab
       tab (lispm-browser-tools--element-rect-script sel)
       (lambda (result err)
         (if err
             (funcall done result t)
           (condition-case parse-err
               (let* ((data (lispm-browser-tools--json-parse (format "%s" result)))
                      (ok (eq (alist-get 'ok data) t)))
                 (if (not ok)
                     (funcall done (lispm-browser-tools--sexp
                                    (list :ok nil :error (or (alist-get 'error data)
                                                             "Element not found")))
                              t)
                   (let ((rect (lispm-browser-tools--rect-sexp (alist-get 'rect data))))
                     (lispm-browser-tools--capture-view
                      xwidget file rect
                      (list :scope 'element
                            :selector sel
                            :tag (intern (downcase (or (alist-get 'tag data) "div")))
                            :rect rect
                            :title (or (alist-get 'title data) "")
                            :url (or (alist-get 'url data) ""))
                      done))))
             (error (funcall done (lispm-browser-tools--sexp
                                   (list :ok nil :error (error-message-string parse-err)))
                             t))))))))))

(lispm-deftool browser_act ((action string "DOM interaction to perform."
                                    :enum ("click" "fill" "type" "select" "scroll" "press"))
                            (target string "Element number from `browser_read' (e.g. \"3\") or CSS selector (optional for scroll/press)."
                                    :optional t)
                            (value string "Text for fill/type, option for select, direction/pixels for scroll, or key name for press."
                                   :optional t)
                            (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                 :optional t))
  "Interact with the live DOM of a LispM Browser tab: click, fill, type, select, scroll or press keys.  Returns an S-expression."
  :permission web
  :deferred t
  :async t
  :keywords '("browser" "click" "fill" "type" "scroll" "interact" "dom" "form")
  (lispm-browser-tools--run-in-tab
   tab (lispm-browser-tools--act-script action target value)
   (lambda (result err)
     (if err
         (funcall done result t)
       (condition-case parse-err
           (let* ((data (lispm-browser-tools--json-parse (format "%s" result)))
                  (ok (eq (alist-get 'ok data) t)))
             (if ok
                 (funcall done (lispm-browser-tools--sexp
                                (list :ok t
                                      :action (intern action)
                                      :target target
                                      :note (or (alist-get 'note data) "Done")
                                      :title (or (alist-get 'title data) "")
                                      :url (or (alist-get 'url data) ""))))
               (funcall done (lispm-browser-tools--sexp
                              (list :ok nil :error (or (alist-get 'error data) "Action failed")))
                        t)))
         (error (funcall done (lispm-browser-tools--sexp
                               (list :ok nil :error (error-message-string parse-err)))
                         t)))))))

(lispm-deftool browser_eval ((script string "JavaScript expression or statements to evaluate in the tab.")
                             (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                  :optional t))
  "Evaluate JavaScript in a live LispM Browser tab and return its value as an S-expression."
  :permission web
  :deferred t
  :async t
  :keywords '("browser" "eval" "javascript" "js" "dom" "webkit" "sexp")
  (lispm-browser-tools--run-in-tab
   tab (lispm-browser-tools--eval-wrapper script)
   (lambda (result err)
     (if err
         (funcall done result t)
       (condition-case parse-err
           (let* ((data (lispm-browser-tools--json-parse (format "%s" result)))
                  (ok (eq (alist-get 'ok data) t)))
             (if ok
                 (funcall done (lispm-browser-tools--sexp
                                (list :ok t :value (alist-get 'value data))))
               (funcall done (lispm-browser-tools--sexp
                              (list :ok nil :error (or (alist-get 'error data) "JavaScript error")))
                        t)))
         (error (funcall done (lispm-browser-tools--sexp
                               (list :ok nil :error (error-message-string parse-err)))
                         t)))))))

(lispm-deftool browser_places ((kind string "Which places to query."
                                     :enum ("both" "history" "bookmarks")
                                     :optional t)
                               (query string "Optional substring filter on title or URL."
                                      :optional t)
                               (limit integer "Maximum entries per section (default 30)."
                                      :optional t))
  "Search or list LispM Browser's browsing history and Emacs browser bookmarks as an S-expression."
  :permission read
  :deferred t
  :keywords '("browser" "history" "bookmarks" "places" "search" "sexp")
  (lispm-browser-tools--sexp
   (lispm-browser-tools-places-sexp (or kind "both") query limit)))

(lispm-deftool browser_bookmark ((tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                      :optional t))
  "Save a LispM Browser tab as an Emacs bookmark.  Returns an S-expression."
  :permission write
  :deferred t
  :keywords '("browser" "bookmark" "save")
  (let* ((buf (lispm-browser-tools-resolve-tab tab))
         (uri (or (lispm-browser-uri buf) ""))
         (title (or (lispm-browser-title buf) "")))
    (lispm-browser-add-bookmark buf)
    (lispm-browser-tools--sexp (list :ok t :title title :url uri))))

(lispm-deftool browser_extensions ((action string "Extension action (default list)."
                                           :enum ("list" "open_page" "open_store" "press")
                                           :optional t)
                                   (id string "Extension ID (required when action is press)."
                                       :optional t))
  "List installed Chrome extensions in LispM Browser, open the extensions page or Chrome Web Store, or press an extension's toolbar button (macOS 15.4+).  Returns an S-expression."
  :permission web
  :class (lambda (action _id)
           (if (equal (or action "list") "list") 'read 'web))
  :deferred t
  :keywords '("browser" "extensions" "chrome" "wallet" "webext" "sexp")
  (lispm-browser-tools--sexp
   (pcase (or action "list")
     ("list"
      (let ((exts (mapcar
                   (lambda (ext)
                     (list :id (plist-get ext :id)
                           :name (plist-get ext :name)
                           :enabled (and (plist-get ext :enabled) t)
                           :pinned (and (plist-get ext :pinned) t)
                           :badge (plist-get ext :badge)))
                   (lispm-browser-extensions-installed))))
        (list :ok t :action 'list :count (length exts) :extensions exts)))
     ("open_page" (lispm-browser-extensions) '(:ok t :action open_page :url "lispm://extensions"))
     ("open_store" (lispm-browser-extensions-store) (list :ok t :action 'open_store :url lispm-browser-extensions-store-url))
     ("press"
      (unless (and id (not (string-empty-p id)))
        (error "Extension id is required for action \"press\""))
      (lispm-browser-extensions-press id)
      (list :ok t :action 'press :id id))
     (_ (error "Unknown browser_extensions action: %s" action)))))

(provide 'lispm-browser-tools)
;;; lispm-browser-tools.el ends here
