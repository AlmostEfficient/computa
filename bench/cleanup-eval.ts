// Run from the project root with bun bench/cleanup-eval.ts. Uses the existing Keychain
// entry and sends only the synthetic phrases below to the configured Gemini API.
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";

const phrases = [
  "Uh, um, make the button blue. No, actually, make it green.",
  "Please send the report on Tuesday. Sorry, I mean Thursday.",
  "I think, I think we should ship tomorrow.",
  "Please keep the number forty seven unchanged.",
  "Uh, can you, um, send me the file?",
  "Set the alarm for six. No, make that seven.",
  "Wassup, wassup, wassup!",
  "Do not delete the backup.",
];
const dir = mkdtempSync("/tmp/codex-cleanup-benchmark-");
const exec = async (...cmd: string[]) => {
  const task = Bun.spawn(cmd, { stdout: "pipe", stderr: "inherit", env: { ...process.env, TMPDIR: dir } });
  const output = await new Response(task.stdout).text();
  if (await task.exited) throw Error(cmd[0] + " failed");
  return output;
};
try {
  const source = await Promise.all([
    "Sources/Computa/Stream/StreamingTranscriber.swift",
    "Sources/Computa/History/TranscriptHistory.swift",
    "Sources/Computa/Stream/GeminiTranscriber.swift",
    "bench/CleanupTrial.swift",
  ].map(path => Bun.file(path).text()));
  const trial = join(dir, "trial.swift");
  await Bun.write(trial, source.join("\n"));
  for (const [i, phrase] of phrases.entries()) {
    const aiff = join(dir, i + ".aiff"), wav = join(dir, i + ".wav");
    await exec("say", "-v", "Samantha", "-o", aiff, phrase);
    await exec("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav);
    const modes = i % 2 ? ["on", "off"] : ["off", "on"];
    const pair = await Promise.allSettled(modes.map(async mode => {
      const row = JSON.parse(await exec("swift", "-swift-version", "6", "-suppress-warnings", trial, mode, wav));
      console.log(JSON.stringify({ i, phrase, ...row }));
    }));
    for (const result of pair) if (result.status === "rejected") throw result.reason;
  }
} finally {
  rmSync(dir, { recursive: true });
}
