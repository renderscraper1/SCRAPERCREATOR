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

export function fetchBodyReadErrorCode(error: unknown, signal: AbortSignal): "fetch_timeout" | "page_too_large" | "fetch_body_failed" {
  if (signal.aborted || (error instanceof Error && error.name === "AbortError")) return "fetch_timeout";
  if (error instanceof Error && error.message === "page_too_large") return "page_too_large";
  return "fetch_body_failed";
}
