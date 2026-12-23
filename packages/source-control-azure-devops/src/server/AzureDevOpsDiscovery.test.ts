import { assert, it } from "@effect/vitest";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as ChildProcessSpawner from "effect/process/ChildProcessSpawner";
import {
  type VcsError,
  VcsProcessExitError,
  VcsProcessSpawnError,
  VcsProcessTimeoutError,
} from "@t3tools/contracts/vcs";

import type * as SourceControlHost from "@t3tools/source-control-core/server/SourceControlHost";
import { probeSourceControlProvider } from "@t3tools/source-control-core/server/discovery";
import { SpawnExecutableResolution } from "@t3tools/shared/shell";

import * as AzureDevOps from "./AzureDevOpsSourceControlProvider.ts";

// Discovery skips CLIs missing from PATH, so these tests put `az` on it to reach the probes.
const probeAzure = (process: SourceControlHost.SourceControlHost["Service"]["process"]) =>
  probeSourceControlProvider({ spec: AzureDevOps.discovery, process, cwd: "/repo" }).pipe(
    Effect.provideService(SpawnExecutableResolution, (command) => command),
  );

const processOutput = (
  stdout: string,
  options?: {
    readonly stderr?: string;
    readonly exitCode?: ChildProcessSpawner.ExitCode;
  },
): SourceControlHost.SourceControlProcessOutput => ({
  exitCode: options?.exitCode ?? ChildProcessSpawner.ExitCode(0),
  stdout,
  stderr: options?.stderr ?? "",
  stdoutTruncated: false,
  stderrTruncated: false,
});

interface CapturingProcess {
  readonly process: SourceControlHost.SourceControlHost["Service"]["process"];
  readonly calls: ReadonlyArray<SourceControlHost.SourceControlProcessInput>;
}

const makeProcess = (
  run: (
    input: SourceControlHost.SourceControlProcessInput,
  ) => Effect.Effect<SourceControlHost.SourceControlProcessOutput, VcsError>,
): CapturingProcess => {
  const calls: SourceControlHost.SourceControlProcessInput[] = [];
  return {
    calls,
    process: {
      run: (input) => {
        calls.push(input);
        return run(input);
      },
    },
  };
};

const isVersionCall = (input: SourceControlHost.SourceControlProcessInput): boolean =>
  input.args[0] === "version";
const isAuthCall = (input: SourceControlHost.SourceControlProcessInput): boolean =>
  input.args[0] === "account";

it.effect(
  "reports Azure CLI as available and still runs the auth probe when `az version` times out",
  () =>
    Effect.gen(function* () {
      const { process, calls } = makeProcess((input) => {
        if (isVersionCall(input)) {
          return Effect.fail(
            new VcsProcessTimeoutError({
              operation: input.operation,
              command: input.command,
              cwd: input.cwd,
              timeoutMs: input.timeoutMs ?? 0,
            }),
          );
        }
        return Effect.succeed(processOutput("azure-user@example.com\n"));
      });

      const item = yield* probeAzure(process);

      assert.strictEqual(item.status, "available");
      assert.strictEqual(item.auth.status, "authenticated");
      assert.deepStrictEqual(item.auth.account, Option.some("azure-user@example.com"));
      assert.ok(
        calls.some(isAuthCall),
        "expected an `account show` auth probe to run after a slow `az version`",
      );
    }),
);

it.effect(
  "reports Azure CLI as missing, ignoring a signed-in auth probe, when `az version` cannot spawn",
  () =>
    Effect.gen(function* () {
      const { process } = makeProcess((input) => {
        if (isVersionCall(input)) {
          return Effect.fail(
            new VcsProcessSpawnError({
              operation: input.operation,
              command: input.command,
              cwd: input.cwd,
              cause: Object.assign(new Error("spawn az ENOENT"), { code: "ENOENT" }),
            }),
          );
        }
        return Effect.succeed(processOutput("azure-user@example.com\n"));
      });

      const item = yield* probeAzure(process);

      assert.strictEqual(item.status, "missing");
      assert.strictEqual(item.auth.status, "unknown");
    }),
);

it.effect(
  "gives the Azure CLI a `az version` probe budget well above its ~6s Windows startup, and reports the version on the happy path",
  () =>
    Effect.gen(function* () {
      const { process, calls } = makeProcess((input) => {
        if (isVersionCall(input)) {
          return Effect.succeed(processOutput("azure-cli: 2.87.0\nextensions: {}\n"));
        }
        return Effect.succeed(processOutput("azure-user@example.com\n"));
      });

      const item = yield* probeAzure(process);

      const versionCall = calls.find(isVersionCall);
      assert.ok(versionCall, "expected a `az version` probe to run");
      // Upstream owns the budget itself, via `probeTimeoutMs` on the Azure spec. This guards
      // the property that matters: az's budget stays clear of its ~6-8s Windows startup, rather
      // than falling back to the 5s default.
      assert.ok(
        (versionCall.timeoutMs ?? 0) >= 15_000,
        `expected the \`az version\` probe timeout to be >= 15000ms, got ${String(versionCall.timeoutMs)}`,
      );
      assert.deepStrictEqual(item.version, Option.some("azure-cli: 2.87.0"));
      assert.strictEqual(item.status, "available");
      assert.strictEqual(item.auth.status, "authenticated");
    }),
);

it.effect(
  "reports available but unauthenticated when `az version` times out and `account show` exits non-zero",
  () =>
    Effect.gen(function* () {
      const { process } = makeProcess((input) => {
        if (isVersionCall(input)) {
          return Effect.fail(
            new VcsProcessTimeoutError({
              operation: input.operation,
              command: input.command,
              cwd: input.cwd,
              timeoutMs: input.timeoutMs ?? 0,
            }),
          );
        }
        return Effect.succeed(
          processOutput("", {
            stderr: "ERROR: Please run 'az login' to setup account.",
            exitCode: ChildProcessSpawner.ExitCode(1),
          }),
        );
      });

      const item = yield* probeAzure(process);

      assert.strictEqual(item.status, "available");
      assert.strictEqual(item.auth.status, "unauthenticated");
    }),
);

it.effect(
  "treats a non-spawn `az version` failure (e.g. a non-zero exit) as present and still runs the auth probe",
  () =>
    Effect.gen(function* () {
      const { process, calls } = makeProcess((input) => {
        if (isVersionCall(input)) {
          return Effect.fail(
            new VcsProcessExitError({
              operation: input.operation,
              command: input.command,
              cwd: input.cwd,
              exitCode: 1,
              detail: "Process exited with a non-zero status.",
            }),
          );
        }
        return Effect.succeed(processOutput("azure-user@example.com\n"));
      });

      const item = yield* probeAzure(process);

      // Only a genuine spawn failure means "missing"; any other runtime failure of
      // `az version` (here a non-zero exit) means the CLI is present, so it stays
      // available and the auth probe still runs. (issue #4)
      assert.strictEqual(item.status, "available");
      assert.strictEqual(item.auth.status, "authenticated");
      assert.ok(
        calls.some(isAuthCall),
        "expected the auth probe to run after a non-spawn `az version` failure",
      );
    }),
);
