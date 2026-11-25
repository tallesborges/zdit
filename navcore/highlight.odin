package navcore

import "base:runtime"
import "core:sync"
import "core:thread"

import "../syntax"

// Syntax highlighting runs on one background thread. Opening a file shows plain
// text at once; the colors appear when the worker publishes the document's spans.

Highlight_State :: enum i32 {
	None, // no highlighting for this file (unsupported, binary, or too large)
	Pending,
	Ready, // doc.spans is valid
	Failed,
}

Highlighter :: struct {
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	queue:   [dynamic]^Document, // guarded by mutex
	quit:    bool, // guarded by mutex
	busy:    ^Document, // guarded by mutex: the document the worker is reading
	retired: [dynamic]^Document, // replaced documents to free once the worker is done with them
	done:    int, // atomic: number of finished jobs
	worker:  ^thread.Thread,
	// Called on the worker thread after each job, for example to wake the UI loop.
	notify:  proc(),
}

// Queues `d` for highlighting when its language is supported.
highlight_request :: proc(h: ^Highlighter, d: ^Document) {
	if d.binary || len(d.text) == 0 || len(d.text) > syntax.MAX_BYTES {
		return
	}
	d.lang = syntax.language_for_file(d.path, d.text)
	if d.lang == .None {
		return
	}
	sync.atomic_store(&d.hl_state, Highlight_State.Pending)
	sync.mutex_lock(&h.mutex)
	append(&h.queue, d)
	sync.mutex_unlock(&h.mutex)
	sync.cond_signal(&h.cond)
	if h.worker == nil {
		h.worker = thread.create_and_start_with_poly_data(h, highlight_worker)
	}
}

// Moves `d` to the front of the queue (the file on screen goes first).
highlight_prioritize :: proc(h: ^Highlighter, d: ^Document) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	for q, i in h.queue {
		if q == d && i > 0 {
			ordered_remove(&h.queue, i)
			inject_at(&h.queue, 0, d)
			return
		}
	}
}

highlight_done_count :: proc(h: ^Highlighter) -> int {
	return sync.atomic_load(&h.done)
}

// Drops a document that was replaced. It is freed now, or by highlight_reap once the
// worker no longer reads it, so a late result for old text never reaches a new document.
highlight_retire :: proc(h: ^Highlighter, d: ^Document) {
	sync.mutex_lock(&h.mutex)
	for q, i in h.queue {
		if q == d {
			ordered_remove(&h.queue, i)
			break
		}
	}
	busy := h.busy == d
	if busy {
		append(&h.retired, d)
	}
	sync.mutex_unlock(&h.mutex)
	if !busy {
		doc_destroy(d)
	}
}

// Frees retired documents that the worker has finished with.
highlight_reap :: proc(h: ^Highlighter) {
	if len(h.retired) == 0 {
		return
	}
	sync.mutex_lock(&h.mutex)
	for i := len(h.retired) - 1; i >= 0; i -= 1 {
		if h.retired[i] != h.busy {
			doc_destroy(h.retired[i])
			unordered_remove(&h.retired, i)
		}
	}
	sync.mutex_unlock(&h.mutex)
}

// Stops the worker. Documents may be freed after this returns.
highlight_stop :: proc(h: ^Highlighter) {
	if h.worker != nil {
		sync.mutex_lock(&h.mutex)
		h.quit = true
		sync.mutex_unlock(&h.mutex)
		sync.cond_broadcast(&h.cond)
		thread.join(h.worker)
		thread.destroy(h.worker)
		h.worker = nil
	}
	for d in h.retired {
		doc_destroy(d)
	}
	delete(h.retired)
	h.retired = nil
	delete(h.queue)
	h.queue = nil
}

// The document's spans. While a new version of a file is being highlighted, these are
// the previous version's spans for the unchanged text (see doc_carry_spans), else nil.
doc_spans :: proc(d: ^Document) -> []syntax.Span {
	if sync.atomic_load(&d.hl_state) == .Ready {
		return d.spans
	}
	return d.interim
}

@(private)
highlight_worker :: proc(h: ^Highlighter) {
	context.allocator = runtime.heap_allocator()
	ctx: syntax.Context
	defer syntax.context_destroy(&ctx)
	for {
		sync.mutex_lock(&h.mutex)
		for len(h.queue) == 0 && !h.quit {
			sync.cond_wait(&h.cond, &h.mutex)
		}
		if h.quit {
			sync.mutex_unlock(&h.mutex)
			return
		}
		d := h.queue[0]
		ordered_remove(&h.queue, 0)
		h.busy = d
		sync.mutex_unlock(&h.mutex)

		spans := syntax.highlight(&ctx, d.text, d.lang)
		free_all(context.temp_allocator)
		if spans != nil {
			d.spans = spans
			sync.atomic_store(&d.hl_state, Highlight_State.Ready)
		} else {
			sync.atomic_store(&d.hl_state, Highlight_State.Failed)
		}
		sync.mutex_lock(&h.mutex)
		h.busy = nil
		sync.mutex_unlock(&h.mutex)
		sync.atomic_add(&h.done, 1)
		if h.notify != nil {
			h.notify()
		}
	}
}
