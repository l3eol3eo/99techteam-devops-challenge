async function show(id, url, pick) {
  const element = document.getElementById(id);

  try {
    const response = await fetch(url, { cache: "no-store" });
    element.textContent = pick(await response.json());
  } catch {
    element.textContent = "unavailable";
  }
}

show("version", "/version.json", (body) => body.version);
show("greeting", "/api/greeting", (body) => body.message);
