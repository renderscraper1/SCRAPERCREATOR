export type EmptyResponseStage = "no_body_stream" | "zero_bytes" | "whitespace_only";

type MimeClass = "text_html" | "application_xhtml_xml" | "application_json" | "other";

function normalizedMimeClass(contentType: string): MimeClass {
  const mime = String(contentType || "").split(";",1)[0].trim().toLowerCase();
  if (mime === "text/html") return "text_html";
  if (mime === "application/xhtml+xml") return "application_xhtml_xml";
  if (mime === "application/json" || mime.endsWith("+json")) return "application_json";
  return "other";
}

export function emptyResponseErrorCode(
  stage: EmptyResponseStage,
  status: number,
  contentType: string,
): string {
  const httpStatus = Number.isInteger(status) && status >= 100 && status <= 599
    ? String(status)
    : "unknown";
  return "empty_response_" + stage + "_http_" + httpStatus + "_" + normalizedMimeClass(contentType);
}

export function isEmptyResponseErrorCode(code: string): boolean {
  return code === "empty_response" ||
    /^empty_response_(?:no_body_stream|zero_bytes|whitespace_only)_http_(?:\d{3}|unknown)_(?:text_html|application_xhtml_xml|application_json|other)$/.test(code);
}


/**
 * Reads a response body with a hard byte limit and abort-aware pending reads.
 * The caller owns the AbortController deadline and remains responsible for
 * clearing its timer after this promise settles.
 */
export async function readLimitedResponseBody(
  body: ReadableStream<Uint8Array>,
  maxBytes: number,
  signal: AbortSignal,
): Promise<Uint8Array> {
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;

  try {
    while (true) {
      if (signal.aborted) throw new DOMException("Aborted", "AbortError");

      let part: ReadableStreamReadResult<Uint8Array>;
      let onAbort: (() => void) | undefined;
      const aborted = new Promise<never>((_resolve, reject) => {
        onAbort = () => {
          // Reject first so reader.cancel() cannot win the race by resolving a pending read as done.
          reject(new DOMException("Aborted", "AbortError"));
          // Do not wait for a remote stream to react to cancellation.
          void reader.cancel().catch(() => {});
        };
        signal.addEventListener("abort", onAbort, { once: true });
      });

      try {
        part = await Promise.race([reader.read(), aborted]);
      } finally {
        if (onAbort) signal.removeEventListener("abort", onAbort);
      }

      if (part.done) break;
      total += part.value.byteLength;
      if (total > maxBytes) {
        try { await reader.cancel(); } catch { /* keep the size error */ }
        throw new Error("page_too_large");
      }
      chunks.push(part.value);
    }
  } catch (error) {
    throw new Error(fetchBodyReadErrorCode(error, signal));
  } finally {
    try { reader.releaseLock(); } catch { /* pending native reads may still settle */ }
  }

  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return merged;
}

export function fetchBodyReadErrorCode(error: unknown, signal: AbortSignal): "fetch_timeout" | "page_too_large" | "fetch_body_failed" {
  if (signal.aborted || (error instanceof Error && error.name === "AbortError")) return "fetch_timeout";
  if (error instanceof Error && error.message === "page_too_large") return "page_too_large";
  return "fetch_body_failed";
}
