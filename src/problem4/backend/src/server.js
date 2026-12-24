import { createApp, readVersion } from "./app.js";

const port = Number(process.env.PORT || 3000);
const server = createApp();

server.listen(port, () => console.log(`listening on ${port}, version ${readVersion()}`));

for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
