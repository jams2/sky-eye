// `sky-eye analyze` (spec §16b): the analysis pipeline as a stateless
// command. Builds the session for base..head, runs the analysis (unless
// skipped) and prints the session JSON on stdout. Starts no server and
// writes no session file, so a client that keeps its own store (the Emacs
// package, docs/emacs.md) needs nothing running.
//
// stdout carries ONLY the JSON: progress, warnings and errors go to stderr,
// and console.log/info are redirected there for the run, so a stray log in
// the pipeline can't corrupt the output.
import { analyzeSession } from "./analyze.ts";
import { buildSession, resolveRange } from "./store.ts";

const usage = () => {
  console.error("usage: sky-eye analyze --base <ref> --head <ref> [--skip-analysis]");
  process.exit(1);
};

function flag(args: string[], name: string): string | undefined {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
}

export async function analyzeCommand(
  args: string[],
  root: string,
  kind: "git" | "jj",
): Promise<void> {
  const base = flag(args, "--base");
  const head = flag(args, "--head");
  if (!base || !head) usage();

  console.log = console.info = console.error;
  try {
    const range = await resolveRange(root, kind, base!, head!);
    const session = await buildSession(root, kind, range, base, head);
    if (!args.includes("--skip-analysis"))
      await analyzeSession(root, kind, session, undefined, (done, total) =>
        console.error(`progress ${done}/${total}`),
      );
    // exit only once stdout has drained: a large session piped to a client
    // would be truncated by an immediate process.exit
    await new Promise<void>((resolve) =>
      process.stdout.write(JSON.stringify(session), () => resolve()),
    );
  } catch (err) {
    console.error(`sky-eye: ${err instanceof Error ? err.message : String(err)}`);
    process.exit(1);
  }
}
