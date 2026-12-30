const userServicePath = "/p2-edge-runtime-poc/user";

Deno.serve(async (request: Request) => {
  const { pathname } = new URL(request.url);

  if (pathname === "/healthz") {
    return Response.json({ status: "ok" });
  }

  if (pathname !== "/poc") {
    return Response.json({ error: "not_found" }, { status: 404 });
  }

  try {
    const worker = await EdgeRuntime.userWorkers.create({
      servicePath: userServicePath,
      memoryLimitMb: 96,
      workerTimeoutMs: 30_000,
      cpuTimeSoftLimitMs: 10_000,
      cpuTimeHardLimitMs: 20_000,
      noModuleCache: true,
      envVars: [],
      context: {
        useReadSyncFileAPI: true,
      },
    });

    return await worker.fetch(
      new Request("http://ed25519-poc.local/run", { method: "GET" }),
    );
  } catch (error) {
    console.error("Failed to start Ed25519 POC user worker:", error);
    return Response.json({
      status: "FAIL",
      error: error instanceof Error ? error.message : String(error),
    }, { status: 500 });
  }
});
