import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, mkdir, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test, { after } from "node:test";
import { createIdCompressor } from "@fluidframework/id-compressor/internal";
import * as interop from "./interop.mjs";
import * as scenarios from "./interop-scenarios.mjs";
import { caseIds, transactionCaseIds } from "./client-interop.mjs";
import {
  assertPreflightProfile,
  artifactReferences,
  corpusCommand,
  createArtifactEvidence,
  failureDiagnostic,
  loadInteropProfile,
  parseTestCount,
  parseInteropOptions,
  requiredLocalBranchSections,
  runInteropCommand,
  validateInteropReport,
  validateLocalBranchSections,
} from "./interop.mjs";
import {
  generateSchedules,
  identifierPairCells,
  requiredFailureCells,
  requiredSchemaRaceCells,
  requiredScenarioCells,
  transactionConstraintCells,
  transactionPairCells,
  writeSeededFailure,
} from "./interop-scenarios.mjs";
import { nativeStorageLoad } from "./summary-interop.mjs";

const oracleDirectory = resolve(import.meta.dirname);
const repository = resolve(oracleDirectory, "../..");
const profilePath = join(repository, "test/fixtures/shared_tree/profile.json");
const round3Fixture = JSON.parse(await readFile(join(
  repository,
  "tools/shared-tree-oracle/fixtures/review-round3.json",
), "utf8"));
const reference = {
  package: "@fluidframework/tree",
  version: "3.1.0",
  commit: "c3c5bf0ecd313362e83fe8a02b7d39e7e0736960",
};
const service = {
  implementation: "floodgate",
  revision: "0eb493fc46d1bb9baf1151a6ccdde93544e057e7",
};
const implementations = ["upstream", "javascript", "erlang"];
const localBranchFieldKinds = [
  "object",
  "map",
  "array",
  "same-array-move",
  "cross-array-move",
  "identifier",
  "transaction",
];
const localBranchPairs = [
  ["upstream", "javascript"],
  ["upstream", "erlang"],
  ["javascript", "erlang"],
];

function localBranchStorage(reader) {
  const version = "summary-version";
  const root = "root-tree";
  const protocol = "protocol-tree";
  const blob = "attributes";
  const snapshotSequenceNumber = 1;
  const encoded = (value) => {
    const bytes = Buffer.from(JSON.stringify(value));
    return {
      responseBody: bytes.toString("base64"),
      hash: createHash("sha256").update(bytes).digest("hex"),
      byteLength: bytes.length,
    };
  };
  if (reader === "upstream") {
    const versions = encoded([{ id: version, treeId: root }]);
    const treeValue = {
      id: root,
      blobs: {},
      trees: {
        ".protocol": {
          id: protocol,
          blobs: { attributes: blob },
          trees: {},
        },
      },
    };
    const tree = encoded(treeValue);
    const attributes = encoded({
      sequenceNumber: snapshotSequenceNumber,
      minimumSequenceNumber: 0,
    });
    return {
      boundaryStorageResponses: [
        {
          operation: "getVersions",
          request: [null, 1],
          versions: [{ id: version, treeId: root }],
          ...versions,
        },
        {
          operation: "getSnapshotTree",
          request: [{ id: version, treeId: root }],
          id: root,
          tree: treeValue,
          ...tree,
        },
        {
          operation: "readBlob",
          id: blob,
          snapshotSequenceNumber,
          ...attributes,
        },
        { operation: "fetchMessages", from: snapshotSequenceNumber },
      ],
      loadEvidence: {
        loadedVersion: version,
        selectedSummaryRequests: [version],
        selectedSummaryTreeId: root,
        selectedTreeRequests: [root],
        selectedBlobRequests: [{
          id: blob,
          byteLength: attributes.byteLength,
          hash: attributes.hash,
          snapshotSequenceNumber,
        }],
        rawLoadIdentity: {
          loadedVersion: version,
          treeId: root,
          protocolTreeId: protocol,
          blobId: blob,
          blobHash: attributes.hash,
          snapshotSequenceNumber,
        },
        snapshotSequenceNumber,
        replayStartSequenceNumber: snapshotSequenceNumber,
        replayEvidence: "upstream-delta-storage",
      },
    };
  }
  const response = (path, value) => {
    const raw = encoded(value);
    return {
      method: "GET",
      status: 200,
      path,
      responseBody: raw.responseBody,
      responseHash: raw.hash,
    };
  };
  const boundaryStorageResponses = [
    response(`/git/commits/${version}`, { sha: version, tree: { sha: root } }),
    response(`/git/trees/${root}`, {
      sha: root,
      tree: [{ path: ".protocol", type: "tree", sha: protocol }],
    }),
    response(`/git/trees/${protocol}`, {
      sha: protocol,
      tree: [{ path: "attributes", type: "blob", sha: blob }],
    }),
    response(`/git/blobs/${blob}`, {
      sha: blob,
      encoding: "base64",
      content: Buffer.from(JSON.stringify({
        sequenceNumber: snapshotSequenceNumber,
        minimumSequenceNumber: 0,
      })).toString("base64"),
    }),
  ];
  const boundaryReplayEvidence = {
    handshakes: [{ initialMessageSequenceNumbers: [snapshotSequenceNumber + 1] }],
    delivered: [],
  };
  return {
    boundaryStorageResponses,
    boundaryReplayEvidence,
    loadEvidence: {
      ...nativeStorageLoad(boundaryStorageResponses, version),
      replayStartSequenceNumber: snapshotSequenceNumber,
      replayEvidence: "native-handshake",
    },
  };
}

function localBranchEvidence(
  overrides = {},
  editOrder = ["branch", "main"],
  storageReader,
) {
  const sourceRevision = "branch-a";
  const revision = -1;
  const originatorId = "branch-origin";
  const changeset = [{ fieldChanges: [{ field: "title" }] }];
  const mergeMessage = { revision, originatorId, changeset };
  const evidence = {
    remoteVisibleBeforeMerge: false,
    survivingRevisions: [`${originatorId}:${revision}`],
    mergeMessages: [mergeMessage],
    passed: true,
    raw: {
      editOrder,
      sourceTrace: [{
        type: "commit",
        local: true,
        revision: sourceRevision,
        branch: "draft",
        actionId: "branch-action",
        eventId: 1,
        kind: "Default",
        factoryAvailable: true,
        handleAcquired: true,
      }],
      targetTrace: [{
        type: "settlement",
        revision: sourceRevision,
        actionId: "branch-action",
        eventId: 1,
        kind: "Default",
        outcome: "FullyApplied",
      }],
      allocationRanges: [{ first: 4, last: 7, sessionId: originatorId }],
      allocationContext: { required: true, operationCount: 1 },
      mergeMessages: [mergeMessage],
      factoryResults: [{
        available: true,
        outcome: "Valid",
        revision: sourceRevision,
        eventId: 1,
        actionId: "branch-action",
      }],
      settlementObservations: [{
        type: "settlement",
        revision: sourceRevision,
        actionId: "branch-action",
        eventId: 1,
        kind: "Default",
        outcome: "FullyApplied",
      }],
      survivingRevisions: [`${originatorId}:${revision}`],
      acceptedOperations: [{
        operationId: `revision:${originatorId}:${revision}`,
        clientId: "branch-client",
        clientSequenceNumber: 1,
        outerSequenceNumber: 1,
        allocations: [{ first: 4, last: 7, sessionId: originatorId }],
        commits: [mergeMessage],
      }],
      acceptedOperationPayloads: [{
        type: "op",
        clientId: "branch-client",
        clientSequenceNumber: 1,
        referenceSequenceNumber: 0,
        sequenceNumber: 1,
        contents: {
          type: "groupedBatch",
          contents: [
            {
              contents: {
                type: "idAllocation",
                contents: {
                  sessionId: originatorId,
                  ids: {
                    firstGenCount: 4,
                    count: 4,
                    requestedClusterSize: 512,
                    localIdRanges: [[4, 4]],
                  },
                },
              },
            },
            {
              contents: {
                type: "component",
                contents: {
                  contents: {
                    content: {
                      contents: {
                        revision,
                        originatorId,
                        changeset,
                      },
                    },
                  },
                },
              },
            },
          ],
        },
      }],
      mergeAttribution: {
        sourceBranch: "draft",
        targetBranch: "main",
        sourceActionIds: ["branch-action"],
        sourceRevisions: [sourceRevision],
        sourceCommitIds: ["draft:1"],
        acceptedRevisions: [`${originatorId}:${revision}`],
      },
      branchCommands: [
        { type: "fork", sourceBranch: "main", targetBranch: "draft" },
        {
          type: "retain",
          branch: "draft",
          name: "retained",
          actionId: "branch-action",
          eventId: 1,
          status: "Valid",
          factoryAvailable: true,
        },
        { type: "merge", sourceBranch: "draft", targetBranch: "main" },
      ],
      retained: {
        actionId: "branch-action",
        eventId: 1,
        revision: sourceRevision,
        revisionResolution: { actionId: "branch-action" },
        transportConnections: [{
          connectionId: "branch-connection",
          clientId: "branch-client",
        }],
      },
      merge: {
        source: "draft",
        target: "main",
        disposed: false,
        authoredCount: 1,
        outboundCount: 1,
      },
      branchResult: {
        branch: "draft",
        revisions: [sourceRevision],
      },
      acceptedBeforeDrop: {
        outerSequenceNumber: 1,
        clientId: "branch-client",
        revisions: [String(revision)],
        heldInbound: {
          heldSequenceNumbers: [1],
          heldFrames: [{
            connectionId: "branch-connection",
            hash: "held-frame-hash",
            sequenceNumbers: [1],
          }],
        },
        transportConnections: [{
          connectionId: "branch-connection",
          state: "opened",
        }],
        beforeDisconnectCheckpoint: {
          clientId: "branch-client",
          sequenceNumber: 0,
        },
        peerReceiptCheckpoint: {
          clientId: "peer-client",
          sequenceNumber: 1,
        },
        afterReconnectCheckpoint: {
          clientId: "branch-client-reconnected",
          sequenceNumber: 1,
        },
      },
      publication: {
        version: "summary-version",
        snapshotSequenceNumber: 1,
      },
      loadEvidence: {
        loadedVersion: "summary-version",
        snapshotSequenceNumber: 1,
        selectedSummaryRequests: ["summary-version"],
        selectedTreeRequests: ["root-tree"],
        selectedBlobRequests: [{ id: "attributes" }],
        rawLoadIdentity: {
          loadedVersion: "summary-version",
          snapshotSequenceNumber: 1,
        },
      },
      boundaryStorageResponses: [{ operation: "getVersions" }],
      resultChecks: [{
        name: "title",
        actual: "branch",
        expected: "branch",
      }],
    },
    ...overrides,
  };
  if (storageReader !== undefined) {
    const storage = localBranchStorage(storageReader);
    evidence.raw.loadEvidence = storage.loadEvidence;
    evidence.raw.boundaryStorageResponses = storage.boundaryStorageResponses;
    evidence.raw.boundaryReplayEvidence = storage.boundaryReplayEvidence;
  }
  return evidence;
}

function localBranchResultChecks(row) {
  const branch = `${row.id}:branch`;
  const main = `${row.id}:main`;
  const value = (label) => ({ kind: "string", value: label });
  if (row.fieldKind === "object") {
    return [
      { name: "title", actual: value(branch), expected: value(branch) },
      ...(row.conflictClass === "unrelated"
        ? [{
            name: "rating",
            actual: { kind: "number", value: main.length },
            expected: { kind: "number", value: main.length },
          }]
        : []),
    ];
  }
  if (row.fieldKind === "map") {
    return [{
      name: "map entries",
      actual: row.conflictClass === "unrelated"
        ? [["branch", value(branch)], ["main", value(main)]]
        : [["branch", value(branch)]],
      expected: row.conflictClass === "unrelated"
        ? [["branch", value(branch)], ["main", value(main)]]
        : [["branch", value(branch)]],
    }];
  }
  if (["array", "transaction"].includes(row.fieldKind)) {
    const left = row.conflictClass === "unrelated"
      ? [value(branch)]
      : [value(branch), value(main)];
    const right = row.conflictClass === "unrelated" ? [value(main)] : [];
    return [
      { name: `${row.fieldKind} left`, actual: left, expected: left },
      { name: `${row.fieldKind} right`, actual: right, expected: right },
    ];
  }
  if (row.fieldKind === "same-array-move") {
    const left = [
      value(`${row.id}:left-1`),
      value(`${row.id}:left-0`),
      value(`${row.id}:left-2`),
    ].map(JSON.stringify);
    const right = row.conflictClass === "unrelated"
      ? [value(main)].map(JSON.stringify)
      : [];
    return [
      { name: "same-array move order", actual: left, expected: left },
      {
        name: "same-array unrelated insertion",
        actual: right,
        expected: right,
      },
    ];
  }
  if (row.fieldKind === "cross-array-move") {
    const destination = (row.conflictClass === "unrelated"
      ? [value(`${row.id}:left-0`), value(main)]
      : [value(`${row.id}:left-0`)]).map(JSON.stringify);
    return [
      { name: "cross-array source", actual: [], expected: [] },
      {
        name: "cross-array destination",
        actual: destination,
        expected: destination,
      },
    ];
  }
  const leftLabels = row.conflictClass === "unrelated"
    ? [branch]
    : [branch, main];
  const rightLabels = row.conflictClass === "unrelated" ? [main] : [];
  const ids = [`${row.id}:id-1`, `${row.id}:id-2`];
  const points = {
    left: leftLabels.map((label, index) => ({ label, id: ids[index] })),
    right: rightLabels.map((label, index) => ({
      label,
      id: ids[leftLabels.length + index],
    })),
  };
  return [
    {
      name: "identifier left labels",
      actual: leftLabels,
      expected: leftLabels,
    },
    {
      name: "identifier right labels",
      actual: rightLabels,
      expected: rightLabels,
    },
    { name: "identifier ids", actual: ids, expected: ids },
    {
      name: "identifier peer arrays",
      actual: {
        [row.authors[0]]: points,
        [row.authors[1]]: structuredClone(points),
      },
      expected: {
        [row.authors[0]]: structuredClone(points),
        [row.authors[1]]: structuredClone(points),
      },
    },
  ];
}

function localBranchReport() {
  const section = () => ({
    reference: { ...reference },
    service: { ...service },
  });
  return {
    localBranchIsolation: {
      ...section(),
      implementations: implementations.map((implementation) => ({
        implementation,
        nestedFork: true,
        parentDisposedChildLive: true,
        ...localBranchEvidence(),
      })),
    },
    localBranchConcurrent: {
      ...section(),
      cells: localBranchPairs.flatMap((authors) =>
        localBranchFieldKinds.flatMap((fieldKind) =>
          ["unrelated", "overlapping"].flatMap((conflictClass) =>
            ["branch-first", "main-first"].flatMap((order) =>
              ["rebase", "direct-merge"].map((strategy) => {
                const row = {
                  id: `local-branch:${authors.join("<->")}:${fieldKind}:${conflictClass}:${order}:${strategy}`,
                  authors,
                  fieldKind,
                  conflictClass,
                  order,
                  strategy,
                  ...localBranchEvidence(
                    {},
                    order === "branch-first" ? ["branch", "main"] : ["main", "branch"],
                  ),
                };
                row.raw.resultChecks = localBranchResultChecks(row);
                if (fieldKind === "identifier") {
                  const peers = row.raw.resultChecks.find(
                    ({ name }) => name === "identifier peer arrays",
                  ).actual;
                  const wholeTree = ({ left, right }) => ({
                    present: true,
                    value: {
                      kind: "object",
                      fields: [
                        ...["left", "right"].map((name) => [
                          name,
                          {
                            kind: "array",
                            elements: (name === "left" ? left : right).map(
                              ({ id, label }) => ({
                                kind: "object",
                                fields: [
                                  ["id", { kind: "string", value: id }],
                                  ["label", { kind: "string", value: label }],
                                ],
                              }),
                            ),
                          },
                        ]),
                      ],
                    },
                  });
                  row.raw.settled = {
                    observations: Object.entries(peers).map(
                      ([implementation, arrays]) => ({
                        implementation,
                        wholeTree: wholeTree(arrays),
                        commits: structuredClone(row.raw.targetTrace),
                      }),
                    ),
                  };
                }
                return row;
              }))))),
    },
    localBranchLifetime: {
      ...section(),
      cells: implementations.flatMap((implementation) =>
        ["preserved-source-repeated-merge", "branch-undo-before-merge"].map((kind) => ({
          id: `local-branch-lifetime:${implementation}:${kind}`,
          implementation,
          kind,
          sourceStatusAfterFirstMerge:
            kind === "preserved-source-repeated-merge"
              ? "BranchValid"
              : "BranchDisposed",
          repeatedMergeAuthoredCount: 0,
          ...localBranchEvidence(),
        })).map((row) => {
          if (row.kind === "preserved-source-repeated-merge") {
            row.raw.branchCommands.findLast(({ type }) => type === "merge")
              .authoredCount = 0;
          }
          return row;
        })),
    },
    localBranchReconnect: {
      ...section(),
      cells: implementations.slice(1).flatMap((writer) =>
        ["pending-main-origin", "accepted-before-drop"].map((kind) => ({
          id: `local-branch-reconnect:${writer}:${kind}`,
          writer,
          kind,
          mergeSubmissionCount: 1,
          ...localBranchEvidence(),
        })).map((row) => {
          row.raw.beforeMerge = {
            observations: [
              {
                implementation: row.writer,
                clientId: "branch-client",
                commits: structuredClone(row.raw.sourceTrace),
              },
              {
                implementation: "upstream",
                clientId: "peer-client",
                commits: [],
              },
            ],
          };
          row.raw.settled = {
            observations: [
              {
                implementation: row.writer,
                clientId: "branch-client-reconnected",
                commits: structuredClone(row.raw.targetTrace),
              },
              {
                implementation: "upstream",
                clientId: "peer-client",
                commits: [],
              },
            ],
          };
          return row;
        })),
    },
    localBranchReloadMatrix: {
      ...section(),
      cells: implementations.flatMap((writer) =>
        ["before-merge", "after-merge"].flatMap((stage) =>
          implementations.map((reader) => ({
            id: `local-branch-reload:${writer}:${stage}:${reader}`,
            writer,
            reader,
            stage,
            historicalBranches: 0,
            continuation: {
              editApplied: true,
              undoApplied: true,
              redoApplied: true,
            },
            ...localBranchEvidence({}, ["branch", "main"], reader),
          })).map((row) => {
            if (row.stage !== "after-merge") return row;
            const changeset = [{ marker: `local-branch-${row.writer}` }];
            row.mergeMessages[0].changeset = changeset;
            row.raw.mergeMessages[0].changeset = structuredClone(changeset);
            row.raw.acceptedOperations[0].commits[0].changeset =
              structuredClone(changeset);
            row.raw.acceptedOperationPayloads[0].contents.contents[1]
              .contents.contents.contents.content.contents.changeset =
                structuredClone(changeset);
            row.raw.mergeResult = structuredClone(row.raw.merge);
            row.raw.mergeWriterCheckpoint = {
              implementation: row.writer,
              clientId: "branch-client",
            };
            return row;
          }))),
    },
  };
}

function reportWithRecordedRow(section, row) {
  const report = localBranchReport();
  const rows = section === "localBranchIsolation"
    ? report[section].implementations
    : report[section].cells;
  const index = rows.findIndex(({ id, implementation }) =>
    (id ?? implementation) === (row.id ?? row.implementation));
  assert(index >= 0, `Missing recorded ${section} row`);
  rows[index] = structuredClone(row);
  return report;
}

test("seeded validation rejects removed and impossible recorded branches", () => {
  for (const [name, mutate] of [
    ["all branch records removed", (item) => { item.localBranches = []; }],
    ["impossible merge record", (item) => {
      item.localBranches = [{
        type: "merge",
        author: "not-a-client",
        source: "never-forked",
        target: "other-document",
        dispose: true,
        repeated: false,
        result: {
          source: "never-forked",
          target: "other-document",
          disposed: true,
        },
      }];
    }],
  ]) {
    const item = structuredClone(round3Fixture.seededBranch.measured);
    const raw = structuredClone(round3Fixture.seededBranch.raw);
    item.checkpoints = structuredClone(raw.checkpoints);
    mutate(item);
    assert.throws(
      () => interop.validateSeededRecord(item, raw),
      /branch/,
      name,
    );
  }
});

test("seeded validation accepts raw fork tree evidence", () => {
  const item = structuredClone(round3Fixture.seededBranch.measured);
  const raw = structuredClone(round3Fixture.seededBranch.raw);
  item.checkpoints = structuredClone(raw.checkpoints);
  const fork = item.localBranches.find(({ type }) => type === "fork");
  fork.result.sourceTree = structuredClone(item.checkpoints[0].observations[0].wholeTree);
  fork.result.branchTree = structuredClone(fork.result.sourceTree);
  assert.doesNotThrow(() => interop.validateSeededRecord(item, raw));
});

test("seeded validation accepts enriched rebase and merge evidence", () => {
  const item = structuredClone(round3Fixture.seededBranch.measured);
  const raw = structuredClone(round3Fixture.seededBranch.raw);
  item.checkpoints = structuredClone(raw.checkpoints);
  const tree = structuredClone(item.checkpoints[0].observations[0].wholeTree);
  const rebase = item.localBranches.find(({ type }) => type === "rebase");
  Object.assign(rebase.result, {
    sourceTree: tree,
    targetBefore: tree,
    targetAfter: tree,
  });
  const merge = item.localBranches.find(({ type }) => type === "merge");
  Object.assign(merge.result, {
    authoredCount: 1,
    outboundCount: 1,
    targetTree: tree,
    sourceStatus: "BranchValid",
  });
  assert.doesNotThrow(() => interop.validateSeededRecord(item, raw));
});

test("seeded validation accepts multiple matching commits in one merge operation", () => {
  const item = structuredClone(round3Fixture.seededBranch.measured);
  const raw = structuredClone(round3Fixture.seededBranch.raw);
  item.checkpoints = structuredClone(raw.checkpoints);
  const marker = item.actions
    .filter(({ type }) => type === "branch-edit").at(-1).edit.value;
  const payload = raw.acceptedOperationPayloads.find((operation) =>
    JSON.stringify(operation).includes(marker));
  const commits = payload.contents.contents;
  const commit = commits.find((entry) => JSON.stringify(entry).includes(marker));
  commits.push(structuredClone(commit));
  raw.acceptedOperations =
    scenarios.acceptedTreeOperations(raw.acceptedOperationPayloads);
  assert.doesNotThrow(() => interop.validateSeededRecord(item, raw));
});

test("seeded transaction rejects an unrelated same-author accepted edit", () => {
  const item = structuredClone(round3Fixture.seededTransaction.measured);
  const raw = structuredClone(round3Fixture.seededTransaction.raw);
  item.checkpoints = structuredClone(raw.checkpoints);
  const transaction = item.transactions[0];
  transaction.commitRevision = "31ab4ed1-f075-4af1-bfeb-7a57e0510da8";
  transaction.acceptedOperation = {
    outerSequenceNumber: 10,
    innerIndex: 1,
    revision: "1028",
    originatorId: "31ab4ed1-f075-4af1-bfeb-7a57e0510da6",
    stableRevision: "31ab4ed1-f075-4af1-bfeb-7a57e0510da8",
  };
  assert.throws(
    () => interop.validateSeededRecord(item, raw),
    /transaction marker|changeset/,
  );
});

test("seeded committed transaction accepts missing local outbound observation", () => {
  const item = structuredClone(round3Fixture.seededTransaction.measured);
  const raw = structuredClone(round3Fixture.seededTransaction.raw);
  item.checkpoints = structuredClone(raw.checkpoints);
  item.localBranches = [];
  item.transactions[0].outboundCount = 0;
  assert.doesNotThrow(() => interop.validateSeededRecord(item, raw));
});

test("recorded branch evidence rejects fabricated target and source identities", () => {
  const report = reportWithRecordedRow(
    "localBranchConcurrent",
    round3Fixture.concurrent,
  );
  const row = report.localBranchConcurrent.cells.find(
    ({ id }) => id === round3Fixture.concurrent.id,
  );
  row.raw.targetTrace = [{}];
  row.raw.settlementObservations = [];
  const source = row.raw.sourceTrace[0];
  source.actionId = "fabricated-source-action";
  source.eventId = 999999;
  row.raw.factoryResults[0].actionId = source.actionId;
  row.raw.factoryResults[0].eventId = source.eventId;
  const retain = row.raw.branchCommands.find(({ type }) => type === "retain");
  retain.actionId = source.actionId;
  retain.eventId = source.eventId;
  row.raw.mergeAttribution.sourceActionIds = [source.actionId];
  row.raw.mergeAttribution.sourceCommitIds =
    [`${source.branch}:${source.eventId}`];

  assert.throws(
    () => validateLocalBranchSections(report),
    /target trace|source action|factory|retain/,
  );
});

test("recorded branch evidence binds source identity to original captured evidence", () => {
  const report = reportWithRecordedRow(
    "localBranchConcurrent",
    round3Fixture.concurrent,
  );
  const row = report.localBranchConcurrent.cells.find(
    ({ id }) => id === round3Fixture.concurrent.id,
  );
  const source = row.raw.sourceTrace[0];
  source.actionId = "never-authored";
  source.eventId = 999999;
  row.raw.retainedResponse.actionId = source.actionId;
  row.raw.retainedResponse.eventId = source.eventId;
  row.raw.retainedResponse.revisionResolution.actionId = source.actionId;
  row.raw.factoryResults[0].actionId = source.actionId;
  row.raw.factoryResults[0].eventId = source.eventId;
  const retain = row.raw.branchCommands.find(({ type }) => type === "retain");
  retain.actionId = source.actionId;
  retain.eventId = source.eventId;
  row.raw.mergeAttribution.sourceActionIds = [source.actionId];
  row.raw.mergeAttribution.sourceCommitIds =
    [`${source.branch}:${source.eventId}`];

  assert.throws(
    () => validateLocalBranchSections(report),
    /retained|before-merge|source event/,
  );
});

test("recorded branch evidence accepts actual target checkout settlements", () => {
  const report = reportWithRecordedRow(
    "localBranchConcurrent",
    round3Fixture.concurrent,
  );
  const row = report.localBranchConcurrent.cells.find(
    ({ id }) => id === round3Fixture.concurrent.id,
  );
  const actual = row.raw.settled.observations
    .find(({ implementation }) => implementation === row.authors[0])
    .commits.filter(({ type }) => type === "settlement");
  row.raw.targetTrace = structuredClone(actual);
  row.raw.settlementObservations = structuredClone(actual);

  assert.doesNotThrow(() => validateLocalBranchSections(report));
});

test("recorded branch evidence rejects missing and invented target settlements", () => {
  for (const mutate of [
    (row) => {
      row.raw.targetTrace = [];
      row.raw.settlementObservations = [];
    },
    (row) => {
      const source = row.raw.sourceTrace[0];
      row.raw.targetTrace = [{
        type: "settlement",
        kind: source.kind,
        outcome: "FullyDropped",
        eventId: source.eventId,
        actionId: source.actionId,
        revision: source.revision,
      }];
      row.raw.settlementObservations =
        structuredClone(row.raw.targetTrace);
    },
  ]) {
    const report = reportWithRecordedRow(
      "localBranchConcurrent",
      round3Fixture.concurrent,
    );
    const row = report.localBranchConcurrent.cells.find(
      ({ id }) => id === round3Fixture.concurrent.id,
    );
    mutate(row);
    assert.throws(
      () => validateLocalBranchSections(report),
      /target settlement|settled checkpoint/,
    );
  }
});

test("recorded identifier results reject copied wrong peer labels", () => {
  const report = reportWithRecordedRow(
    "localBranchConcurrent",
    round3Fixture.identifier,
  );
  const row = report.localBranchConcurrent.cells.find(
    ({ id }) => id === round3Fixture.identifier.id,
  );
  const peers = row.raw.resultChecks.find(
    ({ name }) => name === "identifier peer arrays",
  );
  for (const arrays of Object.values(peers.actual)) {
    for (const point of [...arrays.left, ...arrays.right]) {
      point.label = "WRONG";
    }
  }
  peers.expected = structuredClone(peers.actual);

  assert.throws(
    () => validateLocalBranchSections(report),
    /identifier.*label|peer.*array/,
  );
});

test("recorded identifier results reject moving main between peer arrays", () => {
  const report = reportWithRecordedRow(
    "localBranchConcurrent",
    round3Fixture.identifier,
  );
  const row = report.localBranchConcurrent.cells.find(
    ({ id }) => id === round3Fixture.identifier.id,
  );
  const peers = row.raw.resultChecks.find(
    ({ name }) => name === "identifier peer arrays",
  );
  for (const arrays of Object.values(peers.actual)) {
    arrays.left.push(arrays.right.shift());
  }
  peers.expected = structuredClone(peers.actual);

  assert.throws(
    () => validateLocalBranchSections(report),
    /identifier.*right|peer.*array/,
  );
});

test("recorded reload rejects reader continuations as merge attribution", () => {
  const report = reportWithRecordedRow(
    "localBranchReloadMatrix",
    round3Fixture.contaminatedReload,
  );
  assert.throws(
    () => validateLocalBranchSections(report),
    /merge attribution|merge message/,
  );
});

test("recorded reload rejects invented replay and storage requests", () => {
  const report = reportWithRecordedRow(
    "localBranchReloadMatrix",
    round3Fixture.reload,
  );
  const row = report.localBranchReloadMatrix.cells.find(
    ({ id }) => id === round3Fixture.reload.id,
  );
  row.raw.loadEvidence.replayStartSequenceNumber = 999999;
  row.raw.loadEvidence.selectedSummaryRequests.push("invented-summary");
  row.raw.loadEvidence.selectedTreeRequests.push("invented-tree");
  row.raw.loadEvidence.selectedBlobRequests.push({
    id: "invented-blob",
    byteLength: 1,
    hash: "invented-hash",
  });

  assert.throws(
    () => validateLocalBranchSections(report),
    /replay|request/,
  );
});

test("recorded accepted-before-drop rejects invented client identities", () => {
  const report = reportWithRecordedRow(
    "localBranchReconnect",
    round3Fixture.reconnect,
  );
  const row = report.localBranchReconnect.cells.find(
    ({ id }) => id === round3Fixture.reconnect.id,
  );
  const proof = row.raw.acceptedBeforeDrop;
  proof.beforeDisconnectCheckpoint.clientId = "not-the-accepted-author";
  proof.peerReceiptCheckpoint.clientId = "not-a-real-peer";
  proof.afterReconnectCheckpoint.clientId = "not-a-real-reconnection";

  assert.throws(
    () => validateLocalBranchSections(report),
    /pre-drop author differs|peer receipt differs|reconnect identity differs/,
  );
});

test("local branch validation derives edit order from raw client evidence", () => {
  const report = localBranchReport();
  assert.equal(validateLocalBranchSections(report), report);
  delete report.localBranchConcurrent.cells[0].raw.editOrder;
  assert.throws(
    () => validateLocalBranchSections(report),
    /edit order/,
  );
});

test("local branch validation rejects fabricated traces", () => {
  const report = localBranchReport();
  report.localBranchConcurrent.cells[0].raw.sourceTrace = [{}];
  assert.throws(
    () => validateLocalBranchSections(report),
    /source trace/,
  );
});

test("local branch validation rejects missing fork lifecycle evidence", () => {
  const report = localBranchReport();
  for (const section of [
    report.localBranchIsolation.implementations,
    report.localBranchConcurrent.cells,
    report.localBranchLifetime.cells,
    report.localBranchReconnect.cells,
  ]) {
    for (const row of section) {
      row.raw.branchCommands = row.raw.branchCommands.filter(
        ({ type }) => type !== "fork",
      );
    }
  }
  assert.throws(
    () => validateLocalBranchSections(report),
    /fork command|another checkout/,
  );
});

test("local branch validation rejects a retained factory from another branch", () => {
  const report = localBranchReport();
  const row = report.localBranchConcurrent.cells[0];
  const retain = row.raw.branchCommands.find(({ type }) => type === "retain");
  retain.branch = "main";
  assert.throws(
    () => validateLocalBranchSections(report),
    /retained factory.*checkout/,
  );
});

test("local branch validation rejects disposal before merge", () => {
  const report = localBranchReport();
  const row = report.localBranchLifetime.cells[0];
  row.raw.branchCommands.splice(2, 0, {
    type: "dispose",
    branch: "draft",
    status: "BranchDisposed",
  });
  assert.throws(
    () => validateLocalBranchSections(report),
    /disposed source branch/,
  );
});

test("local branch validation rejects fabricated Pending settlements", () => {
  const report = localBranchReport();
  report.localBranchConcurrent.cells[0].raw.settlementObservations =
    [{ outcome: "Pending" }];
  assert.throws(
    () => validateLocalBranchSections(report),
    /settlement/,
  );
});

test("local branch validation rejects a merge from the wrong branch revision", () => {
  const report = localBranchReport();
  const row = report.localBranchConcurrent.cells[0];
  const wrong = {
    revision: "main-b",
    originatorId: "main-origin",
    changeset: { fieldChanges: [{ field: "rating" }] },
  };
  row.mergeMessages = [wrong];
  row.survivingRevisions = ["main-origin:main-b"];
  row.raw.mergeMessages = [wrong];
  row.raw.survivingRevisions = ["main-origin:main-b"];
  row.raw.acceptedOperations[0].commits = [wrong];
  row.raw.mergeAttribution.acceptedRevisions = ["main-origin:main-b"];
  assert.throws(
    () => validateLocalBranchSections(report),
    /raw accepted operations/,
  );
});

test("local branch validation accepts the recorded nested merge source", () => {
  const report = localBranchReport();
  const row = report.localBranchIsolation.implementations[0];
  row.raw.sourceTrace[0].branch = "nested";
  row.raw.mergeAttribution.sourceBranch = "nested";
  row.raw.mergeAttribution.sourceCommitIds = ["nested:1"];
  row.raw.merge.source = "nested";
  row.raw.branchCommands = [
    { type: "fork", sourceBranch: "main", targetBranch: "parent" },
    { type: "fork", sourceBranch: "parent", targetBranch: "nested" },
    {
      type: "retain",
      branch: "nested",
      name: "retained",
      actionId: "branch-action",
      eventId: 1,
      status: "Valid",
      factoryAvailable: true,
    },
    { type: "merge", sourceBranch: "nested", targetBranch: "main" },
  ];
  assert.equal(validateLocalBranchSections(report), report);
});

test("local branch validation rejects a source event from another checkout", () => {
  const report = localBranchReport();
  const row = report.localBranchIsolation.implementations[0];
  row.raw.mergeAttribution.sourceBranch = "nested";
  row.raw.branchCommands = [
    { type: "fork", sourceBranch: "main", targetBranch: "parent" },
    { type: "fork", sourceBranch: "parent", targetBranch: "nested" },
    {
      type: "retain",
      branch: "draft",
      name: "retained",
      actionId: "branch-action",
      eventId: 1,
      status: "Valid",
      factoryAvailable: true,
    },
    { type: "merge", sourceBranch: "nested", targetBranch: "main" },
  ];
  assert.throws(
    () => validateLocalBranchSections(report),
    /another checkout/,
  );
});

test("local branch validation accepts actual event identity without a revision", () => {
  const report = localBranchReport();
  const row = report.localBranchIsolation.implementations[0];
  const commit = row.raw.sourceTrace[0];
  commit.branch = "draft";
  commit.revision = null;
  row.raw.factoryResults[0].revision = null;
  row.raw.targetTrace[0].revision = null;
  row.raw.settlementObservations[0].revision = null;
  row.raw.mergeAttribution.sourceRevisions = [null];
  row.raw.mergeAttribution.sourceCommitIds = ["draft:1"];
  row.raw.branchResult.revisions = [null];
  assert.equal(validateLocalBranchSections(report), report);
});

test("local branch transaction result checks accept canonical values in both arrays", async () => {
  const cell = {
    id: "transaction-unrelated",
    fieldKind: "transaction",
    conflictClass: "unrelated",
  };
  const branchLabel = `${cell.id}:branch`;
  const mainLabel = `${cell.id}:main`;
  const value = (label) => ({ kind: "string", value: label });
  const checks = await scenarios.assertLocalBranchResult({
    arrayValues: async (path) =>
      path[0] === "left" ? [value(branchLabel)] : [value(mainLabel)],
  }, cell);
  assert.deepEqual(checks, [
    {
      name: "transaction left",
      actual: [value(branchLabel)],
      expected: [value(branchLabel)],
    },
    {
      name: "transaction right",
      actual: [value(mainLabel)],
      expected: [value(mainLabel)],
    },
  ]);
});

test("local branch validation rejects wrong overlapping array order", () => {
  const report = localBranchReport();
  const row = report.localBranchConcurrent.cells.find(({ fieldKind, conflictClass }) =>
    fieldKind === "array" && conflictClass === "overlapping");
  const left = row.raw.resultChecks.find(({ name }) => name === "array left");
  left.actual = left.actual.toReversed();
  left.expected = structuredClone(left.actual);
  assert.throws(
    () => validateLocalBranchSections(report),
    /array left/,
  );
});

test("local branch validation rejects a missing overlapping array result", () => {
  const report = localBranchReport();
  const row = report.localBranchConcurrent.cells.find(({ fieldKind, conflictClass }) =>
    fieldKind === "array" && conflictClass === "overlapping");
  row.raw.resultChecks = row.raw.resultChecks.filter(
    ({ name }) => name !== "array right",
  );
  assert.throws(
    () => validateLocalBranchSections(report),
    /array right/,
  );
});

test("local branch validation rejects unstable identifier identity on a peer", () => {
  const report = localBranchReport();
  const row = report.localBranchConcurrent.cells.find(({ fieldKind }) =>
    fieldKind === "identifier");
  const peers = row.raw.resultChecks.find(
    ({ name }) => name === "identifier peer arrays",
  );
  peers.actual[row.authors[1]].left[0].id = "different-id";
  peers.expected = structuredClone(peers.actual);
  assert.throws(
    () => validateLocalBranchSections(report),
    /stable across peers/,
  );
});

test("local branch validation rejects missing raw accepted operations", () => {
  const report = localBranchReport();
  delete report.localBranchConcurrent.cells[0].raw.acceptedOperations;
  assert.throws(
    () => validateLocalBranchSections(report),
    /accepted operations/,
  );
});

test("accepted-before-drop rejects a missing acceptance watermark", () => {
  const report = localBranchReport();
  const row = report.localBranchReconnect.cells.find(
    ({ kind }) => kind === "accepted-before-drop",
  );
  delete row.raw.acceptedBeforeDrop;
  assert.throws(
    () => validateLocalBranchSections(report),
    /acceptance watermark/,
  );
});

test("accepted-before-drop rejects a missing pre-disconnect identity transition", () => {
  const report = localBranchReport();
  const row = report.localBranchReconnect.cells.find(
    ({ kind }) => kind === "accepted-before-drop",
  );
  row.raw.acceptedBeforeDrop.afterReconnectCheckpoint.clientId =
    row.raw.acceptedBeforeDrop.beforeDisconnectCheckpoint.clientId;
  assert.throws(
    () => validateLocalBranchSections(report),
    /client identity did not change/,
  );
});

test("local branch reload rejects a missing writer publication load", () => {
  const report = localBranchReport();
  delete report.localBranchReloadMatrix.cells[0].raw.loadEvidence;
  assert.throws(
    () => validateLocalBranchSections(report),
    /selected publication evidence/,
  );
});

test("local branch reload rejects copied publication identity with unchanged raw storage", () => {
  const report = localBranchReport();
  const row = report.localBranchReloadMatrix.cells[0];
  row.raw.publication.version = "fabricated-summary";
  row.raw.loadEvidence.loadedVersion = "fabricated-summary";
  row.raw.loadEvidence.rawLoadIdentity.loadedVersion = "fabricated-summary";
  row.raw.loadEvidence.selectedSummaryRequests = ["fabricated-summary"];
  assert.throws(
    () => validateLocalBranchSections(report),
    /select the published summary version|raw storage responses/,
  );
});

test("local branch reload accepts an absent merge settlement callback", () => {
  const report = localBranchReport();
  const row = report.localBranchReloadMatrix.cells.find(
    ({ stage }) => stage === "after-merge",
  );
  row.raw.targetTrace = [];
  row.raw.settlementObservations = [];
  assert.doesNotThrow(() => validateLocalBranchSections(report));
});

test("local branch validation rejects incomplete service evidence", () => {
  const mutations = [
    ["missing section", (report) => { delete report.localBranchIsolation; }],
    ["missing implementation", (report) => {
      report.localBranchIsolation.implementations.pop();
    }],
    ["missing field row", (report) => {
      report.localBranchConcurrent.cells.splice(0, 1);
    }],
    ["wrong edit order", (report) => {
      report.localBranchConcurrent.cells[0].raw.editOrder.reverse();
    }],
    ["missing source trace", (report) => {
      report.localBranchConcurrent.cells[0].raw.sourceTrace = [];
    }],
    ["missing target trace", (report) => {
      delete report.localBranchConcurrent.cells[0].raw.targetTrace;
    }],
    ["missing allocation", (report) => {
      delete report.localBranchConcurrent.cells[0].raw.allocationRanges;
    }],
    ["missing merge message", (report) => {
      report.localBranchConcurrent.cells[0].raw.mergeMessages = [];
    }],
    ["missing factory result", (report) => {
      report.localBranchConcurrent.cells[0].raw.factoryResults = [];
    }],
    ["missing settlement", (report) => {
      delete report.localBranchConcurrent.cells[0].raw.settlementObservations;
    }],
    ["wrong service identity", (report) => {
      report.localBranchLifetime.service.revision = "other";
    }],
    ["missing continuation", (report) => {
      delete report.localBranchReloadMatrix.cells[0].continuation.redoApplied;
    }],
  ];
  for (const [name, mutate] of mutations) {
    const report = localBranchReport();
    mutate(report);
    assert.throws(
      () => validateLocalBranchSections(report),
      undefined,
      name,
    );
  }
});

async function temporaryDirectory(prefix) {
  const directory = await mkdtemp(join(tmpdir(), prefix));
  after(() => rm(directory, { recursive: true, force: true }));
  return directory;
}

test("corpus commands select SharedTree modules with Penlight name filters", () => {
  assert.deepEqual(corpusCommand("erlang"),
    ["test", "--target", "erlang", "--", "--filter", "shared_tree"]);
  assert.deepEqual(corpusCommand("javascript"),
    ["test", "--target", "javascript", "--", "--filter", "shared_tree"]);
});

test("coordinator failure diagnostics retain artifact and cleanup errors", () => {
  const cause = {
    code: "facade-error",
    operation: "array-insert",
    message: "identifier field is absent",
  };
  const error = Object.assign(new Error("primary failure"), {
    code: "PRIMARY",
    cause,
    artifactCaptureError: Object.assign(new Error("artifact write failed"), {
      code: "ENOTDIR",
    }),
    cleanupErrors: [
      Object.assign(new Error("client close failed"), { code: "ECONNRESET" }),
      new Error("container dispose failed"),
    ],
  });

  assert.deepEqual(failureDiagnostic(error), {
    name: "Error",
    message: "primary failure",
    code: "PRIMARY",
    stack: error.stack,
    cause,
    artifactCaptureError: {
      name: "Error",
      message: "artifact write failed",
      code: "ENOTDIR",
      stack: error.artifactCaptureError.stack,
    },
    cleanupErrors: [
      {
        name: "Error",
        message: "client close failed",
        code: "ECONNRESET",
        stack: error.cleanupErrors[0].stack,
      },
      {
        name: "Error",
        message: "container dispose failed",
        stack: error.cleanupErrors[1].stack,
      },
    ],
  });
});

test("kind source artifacts reuse existing evidence references", async () => {
  const { expected, report } = await validFixture();
  for (const item of report.undoRedoKinds.implementations) {
    item.sourceArtifacts =
      expected.artifacts.get(item.artifacts[0]).claim.raw.sourceArtifacts;
  }

  const references = artifactReferences(report);

  assert.equal(new Set(references).size, references.length);
  for (const item of report.undoRedoKinds.implementations) {
    for (const reference of item.sourceArtifacts) {
      assert(references.includes(reference));
    }
  }
});

test("failed status publication preserves the primary coordinator failure", async () => {
  const directory = await temporaryDirectory("watershed-status-failure-");
  await mkdir(join(directory, "status.json.tmp"));
  const primary = Object.assign(new Error("primary acceptance failure"), {
    code: "PRIMARY",
  });

  await assert.rejects(() => interop.recordAcceptanceFailure({
    runDirectory: directory,
    error: primary,
    runId: "status-failure-run",
    profileDigest: "profile-digest",
  }), (error) => error === primary);

  assert(primary.statusPublicationError instanceof Error);
  const artifact = JSON.parse(await readFile(primary.failurePath, "utf8"));
  assert.equal(artifact.kind, "coordinator-failure");
  assert.equal(artifact.error.message, "primary acceptance failure");
  assert.equal(artifact.error.code, "PRIMARY");
});

test("failed status publication preserves a frozen primary error", async () => {
  const directory = await temporaryDirectory("watershed-frozen-failure-");
  await mkdir(join(directory, "status.json.tmp"));
  const primary = Object.freeze(new Error("frozen primary failure"));

  await assert.rejects(() => interop.recordAcceptanceFailure({
    runDirectory: directory,
    error: primary,
    runId: "frozen-failure-run",
    profileDigest: "profile-digest",
  }), (error) => error === primary);

  const artifact = JSON.parse(
    await readFile(join(directory, "failure.json"), "utf8"),
  );
  assert.equal(artifact.error.message, "frozen primary failure");
});

function observations(prefix, sequenceNumber, pendingTreeCount = 0) {
  return implementations.map((implementation) => ({
    implementation,
    instanceId: `${prefix}-${implementation}`,
    sequenceNumber,
    pendingTreeCount,
    inflightSubmissionCount: pendingTreeCount,
    wholeTree: {
      schemaId: "org.watershed.shared-tree.m1.Root",
      fields: { title: `${prefix}-${sequenceNumber}` },
    },
    ...(implementation === "upstream" ? {} : { reconnectRetries: [] }),
  }));
}

function deterministicEvidence(cell) {
  const orderedAuthors = cell.order == null
    ? cell.authors
    : [
      cell.order.slice(0, -"-first".length),
      ...cell.authors.filter((author) =>
        author !== cell.order.slice(0, -"-first".length)),
    ];
  const submissions = orderedAuthors.map((author, index) => ({
    author,
    outerSequenceNumber: 9 + index,
    innerIndex: 0,
    referenceSequenceNumber: 8,
    batchId: `${cell.id}-batch-${index}`,
    revision: index,
    originatorId: `${cell.id}-origin-${index}`,
    allocations: [{
      sessionId: `${cell.id}-session-${index}`,
      first: 0,
      last: 3,
    }],
  }));
  const evidence = {
    authoredPrefixes: cell.authors.map((author) => ({
      author,
      referenceSequenceNumber: 8,
    })),
    submissions,
    notifications: {
      intermediateLocalAuthors: [...cell.authors],
      settledRemoteObservers: implementations.filter(
        (implementation) => !cell.authors.includes(implementation),
      ),
    },
  };
  if (cell.family === "grouped-commits") {
    const commitCount = cell.authors[0] === "upstream" ? 3 : 1;
    const allocations = [{
      sessionId: `${cell.id}-group-session`,
      first: 0,
      last: 8,
    }];
    const commits = Array.from({ length: commitCount }, (_value, index) => ({
      innerIndex: index + allocations.length,
      revision: index,
      originatorId: cell.authors[0],
    }));
    evidence.grouped = {
      outerSequenceNumber: 12,
      commits,
      allocations,
    };
    evidence.submissions = commits.map((commit) => ({
      author: cell.authors[0],
      outerSequenceNumber: 12,
      innerIndex: commit.innerIndex,
      referenceSequenceNumber: 8,
      ...(cell.authors[0] === "upstream"
        ? {}
        : { batchId: `${cell.id}-batch` }),
      revision: commit.revision,
      originatorId: commit.originatorId,
      allocations,
    }));
  }
  if (["parent-replacement-child-edit", "detached-child-reconciliation"]
    .includes(cell.family)) {
    evidence.retained = {
      upstreamReference: { before: { x: 1, y: 2 }, after: { x: 42, y: 2 } },
      removed: [{ x: 42, y: 2 }],
      refreshers: [[1, 2], [42, 2]],
      summaryConsumed: true,
      continuationObserved: true,
    };
  }
  if (cell.family === "delivery-duplicates-gaps") {
    evidence.delivery = {
      heldSequenceNumbers: [10, 11],
      deliveredSequenceNumbers: [11, 10, 10],
      duplicateSequenceNumber: 10,
      gapRepairObserved: true,
      duplicateInvalidations: 0,
      duplicateAllocations: 0,
    };
  }
  if (cell.family === "multi-session-ids") {
    evidence.sessions = implementations.map((implementation, index) => ({
      implementation,
      before: `${cell.id}-before-${index}`,
      after: `${cell.id}-after-${index}`,
      restored: `${cell.id}-before-${index}`,
      restoredAfter: `${cell.id}-before-${index}`,
    }));
  }
  if (cell.profile === "array") {
    const deleted = ["array-insert-remove", "array-overlapping-remove"]
      .includes(cell.family)
      || (cell.family === "array-move-delete"
        && cell.order !== `${cell.authors[1]}-first`);
    evidence.array = {
      finalTree: { present: true, value: { kind: "object", fields: [] } },
      retainedObjectReferences: [!deleted, !deleted],
      childEditObserved: ["array-move-child-edit", "array-summary-tail"]
        .includes(cell.family),
    };
  }
  return evidence;
}

function measuredPayload(item) {
  return {
    id: item.id,
    documentId: item.documentId,
    instanceIds: item.instanceIds,
    authorCoverage: item.authorCoverage,
    checkpoints: item.checkpoints,
    evidence: item.evidence,
  };
}

function reloadMeasuredPayload(item) {
  return Object.fromEntries(Object.entries(item)
    .filter(([name]) => name !== "artifacts"));
}

function measured(prefix, cell, artifact) {
  const authors = cell.authors;
  return {
    runId: "current",
    profileDigest: "set-by-builder",
    documentId: `document-${prefix}`,
    instanceIds: Object.fromEntries(implementations.map((implementation) =>
      [implementation, `${prefix}-${implementation}`])),
    authorCoverage: [...authors],
    checkpoints: [
      {
        label: "initial",
        stage: "quiescent",
        observations: observations(prefix, 6),
      },
      {
        label: "optimistic",
        stage: "intermediate",
        observations: observations(prefix, 8, 1),
      },
      {
        label: "settled",
        stage: "quiescent",
        observations: observations(prefix, 12),
      },
    ],
    evidence: deterministicEvidence(cell),
    artifacts: [artifact],
    passed: true,
    skipped: false,
  };
}

async function validFixture() {
  const owned = await temporaryDirectory("watershed-interop-test-");
  await mkdir(join(owned, "evidence"));
  const loaded = await loadInteropProfile(profilePath);
  const artifactFiles = new Map();
  const revisionIds = new Map();
  const outboundRecord = (
    revision,
    eventId,
    clientId = "native-client",
    clientSequenceNumber = eventId,
    classification = "original",
  ) => ({
    sendId: eventId,
    classification,
    operationId: `revision:${revision}:-1`,
    clientId,
    clientInstanceId: `${clientId}-instance`,
    transportId: clientId,
    connectionEpoch: 1,
    clientSequenceNumber,
    authoredEventId: eventId,
    stableRevision: revision,
    payload: {
      clientId,
      messageBatches: [[{
        type: "op",
        clientSequenceNumber,
        referenceSequenceNumber: 0,
        contents: {
          type: "component",
          contents: {
            contents: {
              content: {
                contents: {
                  revision: -1,
                  originatorId: revision,
                  changeset: [],
                },
              },
            },
          },
        },
      }]],
    },
  });
  const withTransportEvidence = (result) => {
    const outboundRecords = result.outboundRecords.map((record) => ({
      ...record,
      transportId: "connection-1",
      connectionEpoch: 1,
    }));
    return {
      ...result,
      outboundRecords,
      revisionResolution: {
        actionId: result.actionId,
        localRevision: null,
        stableRevision: result.revision ?? result.submittedRevisions?.[0],
      },
      transportConnections: [{
        connectionId: "connection-1",
        epoch: 1,
        state: "opened",
      }],
      transportObservations: outboundRecords.map((record, index) => ({
        occurrenceId: index + 1,
        connectionId: "connection-1",
        submissions: [structuredClone(record.payload)],
      })),
    };
  };
  const acceptedOperation = (
    revision,
    eventId,
    clientId = "native-client",
    clientSequenceNumber = eventId,
  ) => ({
    operationId: `revision:${revision}:-1`,
    clientId,
    clientSequenceNumber,
    outerSequenceNumber: 100 + clientSequenceNumber,
    commits: [{
      revision: -1,
      originatorId: revision,
      changeset: [],
    }],
  });
  const acceptedPayload = ({
    clientId,
    clientSequenceNumber,
    outerSequenceNumber,
    commits,
  }, stableRevision) => ({
    type: "op",
    clientId,
    clientSequenceNumber,
    referenceSequenceNumber: 0,
    sequenceNumber: outerSequenceNumber,
    contents: {
      type: "groupedBatch",
      contents: [
        {
          contents: {
            type: "idAllocation",
            contents: {
              sessionId: stableRevision,
              ids: { firstGenCount: 1, count: 1, requestedClusterSize: 512,
                localIdRanges: [[1, 1]] },
            },
          },
        },
        {
          contents: {
            type: "component",
            contents: {
              contents: {
                content: {
                  contents: commits[0],
                },
              },
            },
          },
        },
      ],
    },
  });
  function artifact(kind, subject, documentId, extra = {}) {
    const name = `${kind}-${subject}`.replace(/[^a-z0-9.-]+/gi, "_");
    const reference = `evidence/${name}.json`;
    const pending = [extra.raw, extra.measured];
    while (pending.length > 0) {
      const value = pending.pop();
      if (!value || typeof value !== "object") continue;
      if (Array.isArray(value.authoredEventIds)
        && value.authoredEventIds.length === 1
        && value.actionId === undefined) {
        value.actionId = `event-${value.authoredEventIds[0]}`;
      }
      if (Array.isArray(value.outboundRecords)
        && value.revisionResolution === undefined) {
        value.revisionResolution = {
          actionId: value.actionId,
          localRevision: null,
          stableRevision: value.revision ?? value.submittedRevisions?.[0],
        };
      }
      if (Array.isArray(value.outboundRecords)
        && value.transportObservations === undefined) {
        const transport = withTransportEvidence(value);
        value.outboundRecords = transport.outboundRecords;
        value.transportConnections = transport.transportConnections;
        value.transportObservations = transport.transportObservations;
      }
      pending.push(...Object.values(value));
    }
    if (Array.isArray(extra.raw?.acceptedOperations)
      && extra.raw.acceptedOperationPayloads === undefined) {
      const revisions = new Map();
      const values = [extra.raw];
      while (values.length > 0) {
        const value = values.pop();
        if (!value || typeof value !== "object") continue;
        if (Array.isArray(value.outboundRecords)) {
          for (const record of value.outboundRecords) {
            revisions.set(
              `${record.clientId}:${record.clientSequenceNumber}`,
              record.stableRevision,
            );
            const hash = createHash("sha256").update(record.stableRevision)
              .digest("hex");
            revisionIds.set(record.stableRevision,
              `${hash.slice(0, 8)}-${hash.slice(8, 12)}-4${hash.slice(13, 16)}-8${hash.slice(17, 20)}-${hash.slice(20, 32)}`);
          }
        }
        values.push(...Object.values(value));
      }
      extra.raw.acceptedOperationPayloads = extra.raw.acceptedOperations.map(
        (operation) => {
          const fallback = createHash("sha256")
            .update(String(operation.commits[0].revision)).digest("hex");
          return acceptedPayload(
            operation,
            revisions.get(
              `${operation.clientId}:${operation.clientSequenceNumber}`,
            ) ?? `${fallback.slice(0, 8)}-${fallback.slice(8, 12)}-4${fallback.slice(13, 16)}-8${fallback.slice(17, 20)}-${fallback.slice(20, 32)}`,
          );
        },
      );
      extra.raw.initialCompressorState = createIdCompressor().serialize(false);
    }
    for (const observation of extra.raw?.boundaryStorageResponses ?? []) {
      let response;
      if (observation.storageResponse) {
        const identity = observation.storageResponse;
        observation.method = "GET";
        response = identity.kind === "commit"
          ? { sha: identity.requestedId, tree: { sha: identity.treeId } }
          : identity.kind === "tree"
            ? { sha: identity.requestedId, tree: identity.entries.map(({ id, ...entry }) =>
                ({ ...entry, sha: id })) }
            : { sha: identity.requestedId, encoding: "base64",
                content: Buffer.from(JSON.stringify({
                  sequenceNumber: identity.snapshotSequenceNumber,
                  minimumSequenceNumber: 0,
                })).toString("base64") };
      } else if (observation.operation === "getVersions") {
        observation.request = [null, 1];
        response = observation.versions;
      } else if (observation.operation === "getSnapshotTree") {
        observation.request = [{
          id: extra.raw.load.loadedVersion,
          treeId: observation.id,
        }];
        response = observation.tree;
      } else if (observation.operation === "readBlob") {
        response = { sequenceNumber: observation.snapshotSequenceNumber,
          minimumSequenceNumber: 0 };
      } else continue;
      const bytes = Buffer.from(JSON.stringify(response));
      observation.responseBody = bytes.toString("base64");
      observation[observation.storageResponse ? "responseHash" : "hash"] =
        createHash("sha256").update(bytes).digest("hex");
      if (observation.operation === "readBlob") observation.byteLength = bytes.length;
    }
    artifactFiles.set(reference, {
      formatVersion: 1,
      runId: "current",
      profileDigest: loaded.profileDigest,
      kind,
      subject,
      documentId,
      ...extra,
    });
    return reference;
  }
  const rawGates = () => ({
    raw: {
      gates: {
        javascript: { reconnectRetries: [] },
        erlang: { reconnectRetries: [] },
      },
    },
  });
  const deterministic = requiredScenarioCells().map((cell, index) => {
    const prefix = `deterministic-${index}`;
    const item = {
      ...cell,
      ...measured(prefix, cell, undefined),
    };
    item.artifacts = [artifact(
      "deterministic",
      cell.id,
      item.documentId,
      { measured: measuredPayload(item), ...rawGates() },
    )];
    return item;
  });
  const reconnect = implementations.slice(1).flatMap((target) =>
    caseIds.map((caseId, index) => {
      const subject = `${target}:${caseId}`;
      const documentId = `reconnect-${subject}`;
      return {
        target,
        caseId,
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "fluid-3.1.0-fixed-object",
        documentId,
        passed: true,
        skipped: false,
        evidence: {
          sequenceNumber: 20,
          clientId: `${target}-${caseId}`,
          pendingTreeCount: 0,
          checkpoints: ["initial", "intermediate", "final"].map((label) => ({
            label,
            sequenceNumber: 20,
            clientId: `${target}-${caseId}`,
            pendingTreeCount: 0,
            values: {},
            events: [],
          })),
          submissions: [{
            sequenceNumber: 20,
            batchId: `${target}-${index}`,
            revision: index,
            originatorId: target,
          }],
          artifacts: [artifact("reconnect", subject, documentId)],
          ...(caseId === "detached-repair"
            ? { repairValues: [[1, 2], [42, 2]] }
            : {}),
        },
      };
    }));
  const failures = requiredFailureCells().map((cell) => ({
    ...cell,
    runId: "current",
    profileDigest: loaded.profileDigest,
    documentId: `failure-${cell.id}`,
    outcome: "refused",
    stage: cell.expectedStage,
    typedError: {
      code: cell.errorCode,
      operation: cell.errorOperation,
      message: cell.diagnosticTerms.join(" "),
    },
    clientState: cell.clientState,
    partialMutationObserved: false,
    unrelatedDocumentPassed: true,
    artifacts: [artifact("failure", cell.id, `failure-${cell.id}`)],
    ...(cell.kind === "local-refusal" ? {
      before: { root: { title: "" }, pendingTreeCount: 0 },
      after: { root: { title: "" }, pendingTreeCount: 0, events: [] },
      outboundTreeMessages: 0,
      continuationPeerObserved: true,
      writableTreeExposedAfterRefusal: true,
    } : {
      writableTreeExposedAfterRefusal: false,
    }),
  }));
  const seeded = generateSchedules({ seed: 42, iterations: 300 })
    .map((schedule, index) => {
    const prefix = `seeded-${index}`;
    const item = {
      ...schedule,
      ...measured(prefix, {
        id: String(index),
        family: "seeded",
        authors: implementations,
      }, undefined),
      identityMapping: Object.fromEntries(implementations.map((implementation) => [
        implementation,
        {
          instanceId: `${prefix}-${implementation}`,
          clientIds: [`${prefix}-${implementation}-client`],
          originatorIds: [`${prefix}-${implementation}-origin`],
          revisions: [index],
          sessionIds: [`${prefix}-${implementation}-session`],
        },
      ])),
      summaries: schedule.actions
        .filter(({ type }) => type === "summarize")
        .map(({ author }) => ({ author, result: { version: `${prefix}-version` } })),
      reloads: schedule.actions
        .filter(({ type }) => type === "reload")
        .map(({ author }) => ({
          author,
          instanceId: `${prefix}-${author}-fresh`,
          observation: { wholeTree: { schemaId: "Root" } },
          selectedSummaryRequests: [],
        })),
      schemaTransitions: schedule.actions
        .filter(({ type }) => [
          "schema-compatibility",
          "schema-upgrade",
          "open-view",
        ].includes(type))
        .map(({ type, author, view, fromView }) => ({
          operation: type,
          author,
          view,
          ...(fromView === undefined ? {} : { fromView }),
          ...(type === "schema-compatibility" ? {
            compatibility: {
              canView: false,
              canUpgrade: true,
              isEquivalent: false,
            },
          } : {}),
        })),
      transactions: schedule.actions
        .map((action, actionIndex) => ({ action, actionIndex }))
        .filter(({ action }) => action.type === "transaction")
        .map(({ action, actionIndex }) => ({
          author: action.author,
          constraints: action.constraints,
          requestedResult: action.result,
          outcome: action.result === "abort" ? "aborted" : "committed",
          editsApplied: action.edits.length,
          nestedScopes: action.edits.filter(({ op }) => op === "transaction").length,
          commitRevision: action.result === "abort"
            ? null
            : String((index + 1) * 1000 + actionIndex),
          outboundCount: action.result === "abort" ? 0 : 1,
          acceptedOperation: action.result === "abort"
            ? null
            : {
                outerSequenceNumber: index + 1,
                innerIndex: 1,
                revision: String((index + 1) * 1000 + actionIndex),
                originatorId: `${prefix}-${action.author}-origin`,
              },
          events: [],
        })),
      localBranches: schedule.actions
        .filter(({ type }) => type === "fork" || type.startsWith("branch-"))
        .map((action, branchIndex) => {
          const eventId = 10 + branchIndex;
          const actionId = `branch-event-${eventId}`;
          if (action.type === "fork") {
            return {
              type: "fork",
              author: action.author,
              source: action.source,
              name: action.name,
              result: {
                name: action.name,
                source: action.source,
                status: "BranchValid",
              },
            };
          }
          if (action.type === "branch-edit") {
            return {
              type: "edit",
              author: action.author,
              branch: action.branch,
              edit: action.edit,
              result: {
                branch: action.branch,
                authoredCount: 1,
                outboundCount: 0,
                observation: null,
              },
            };
          }
          if (action.type === "branch-retain") {
            return {
              type: "retain",
              author: action.author,
              branch: action.branch,
              name: action.name,
              result: {
                name: action.name,
                kind: action.lifecycle === "branch-undo" ? "Undo" : "Default",
                factoryAvailable: true,
                status: "Valid",
                eventId,
                actionId,
                revision: `${prefix}-${action.lifecycle}-${branchIndex}`,
              },
            };
          }
          if (action.type === "branch-revert") {
            return {
              type: action.lifecycle,
              author: action.author,
              name: action.name,
              dispose: action.dispose,
              result: {
                name: action.name,
                authoredKind: action.lifecycle === "branch-redo" ? "Redo" : "Undo",
                status: action.dispose ? "Disposed" : "Valid",
                authoredCount: 1,
                outboundCount: 0,
                authoredEventIds: [eventId],
                actionId,
              },
            };
          }
          if (action.type === "branch-rebase") {
            return {
              type: "rebase",
              author: action.author,
              source: action.source,
              target: action.target,
              result: { source: action.source, target: action.target },
            };
          }
          if (action.type === "branch-merge") {
            return {
              type: "merge",
              author: action.author,
              source: action.source,
              target: action.target,
              dispose: action.dispose,
              repeated: action.repeated === true,
              result: {
                source: action.source,
                target: action.target,
                disposed: action.dispose,
              },
            };
          }
          return {
            type: "dispose",
            author: action.author,
            name: action.name,
            result: { name: action.name, status: "BranchDisposed" },
          };
        }),
      undoRedo: schedule.actions
        .filter(({ type }) => ["retain", "revert", "dispose"].includes(type))
        .map((action) => ({
          type: action.type === "revert" ? action.lifecycle : action.type,
          lifecycle: action.lifecycle,
          author: action.author,
          name: action.name,
          ...(action.dispose === undefined ? {} : { dispose: action.dispose }),
          result: action.type === "retain"
            ? withTransportEvidence({
                name: action.name,
                kind: action.lifecycle === "undo" ? "Undo" : "Default",
                factoryAvailable: true,
                status: "Valid",
                eventId: action.lifecycle === "undo" ? 2 : 1,
                actionId: `event-${action.lifecycle === "undo" ? 2 : 1}`,
                revision: `${prefix}-${action.lifecycle === "undo"
                  ? "undo"
                  : "default"}`,
                outboundRecords: [outboundRecord(
                  `${prefix}-${action.lifecycle === "undo" ? "undo" : "default"}`,
                  action.lifecycle === "undo" ? 2 : 1,
                  `${prefix}-${action.author}`,
                )],
              })
            : action.type === "revert"
              ? withTransportEvidence({
                  name: action.name,
                  authoredKind: action.lifecycle === "redo" ? "Redo" : "Undo",
                  status: action.dispose ? "Disposed" : "Valid",
                  settlement: "Pending",
                  authoredCount: 1,
                  outboundCount: 1,
                  authoredEventIds: [action.lifecycle === "redo" ? 3 : 2],
                  actionId: `event-${action.lifecycle === "redo" ? 3 : 2}`,
                  submittedRevisions: [
                    `${prefix}-${action.lifecycle}`,
                  ],
                  outboundRecords: [outboundRecord(
                    `${prefix}-${action.lifecycle}`,
                    action.lifecycle === "redo" ? 3 : 2,
                    `${prefix}-${action.author}`,
                  )],
                })
              : {
                  name: action.name,
                  status: "Disposed",
                },
        })),
    };
    const lifecycleAuthor = item.actions.find(
      ({ type, lifecycle }) => type === "retain" && lifecycle === "edit",
    )?.author;
    const lifecycleObservation = item.checkpoints.at(-1).observations.find(
      ({ implementation }) => implementation === lifecycleAuthor,
    );
    lifecycleObservation.commits = [
      {
        type: "commit",
        kind: "Default",
        local: true,
        factoryAvailable: true,
        handleAcquired: true,
        eventId: 1,
        actionId: "event-1",
        revision: `${prefix}-default`,
      },
      {
        type: "commit",
        kind: "Undo",
        local: true,
        factoryAvailable: true,
        handleAcquired: true,
        eventId: 2,
        actionId: "event-2",
        revision: `${prefix}-undo`,
      },
      {
        type: "settlement",
        kind: "Undo",
        outcome: "FullyApplied",
        eventId: 2,
        actionId: "event-2",
        revision: `${prefix}-undo`,
      },
      {
        type: "commit",
        kind: "Redo",
        local: true,
        factoryAvailable: true,
        handleAcquired: true,
        eventId: 3,
        actionId: "event-3",
        revision: `${prefix}-redo`,
      },
      {
        type: "settlement",
        kind: "Redo",
        outcome: "FullyApplied",
        eventId: 3,
        actionId: "event-3",
        revision: `${prefix}-redo`,
      },
    ];
    for (const [branchIndex, action] of item.actions
      .filter(({ type }) => ["branch-retain", "branch-revert"].includes(type))
      .entries()) {
      const record = item.localBranches.find(({ name, type }) =>
        name === action.name
        && (action.type === "branch-retain"
          ? type === "retain"
          : type === action.lifecycle));
      lifecycleObservation.commits.push({
        type: "commit",
        kind: action.lifecycle === "branch-redo" ? "Redo"
          : action.lifecycle === "branch-undo" ? "Undo"
            : "Default",
        local: true,
        factoryAvailable: true,
        handleAcquired: true,
        eventId: record.result.eventId ?? record.result.authoredEventIds[0],
        actionId: record.result.actionId,
        revision: `${prefix}-branch-${branchIndex}`,
        branch: action.branch ?? item.actions.findLast(
          ({ type }) => type === "branch-edit",
        ).branch,
      });
    }
    item.evidence.rawSequencedOperationCount = 30;
    const releaseActions = item.actions.filter(({ type }) => type === "release");
    const outboundActions = releaseActions.filter(({ direction }) => direction === "outbound");
    const acceptedSequenceNumbers = outboundActions.map((_action, releaseIndex) =>
      21 + releaseIndex);
    for (const [releaseIndex, action] of outboundActions.entries()) {
      const submission = item.evidence.submissions.find(
        ({ author }) => author === action.author,
      );
      submission.outerSequenceNumber = acceptedSequenceNumbers[releaseIndex];
    }
    item.evidence.releases = releaseActions.map((action) => {
      if (action.direction === "outbound") {
        const releaseIndex = outboundActions.indexOf(action);
        return {
          author: action.author,
          direction: "outbound",
          order: "fifo",
          afterSequence: 20 + releaseIndex,
          pendingTreeCount: 1,
          acceptedCommitCount: 1,
          acceptedSequenceNumbers: [acceptedSequenceNumbers[releaseIndex]],
        };
      }
      return action.author === "upstream"
        ? {
          author: "upstream",
          direction: "inbound",
          order: "fifo",
          receivedThrough: acceptedSequenceNumbers.at(-1),
          queuedCount: acceptedSequenceNumbers.length,
        }
        : {
          author: action.author,
          direction: "inbound",
          order: action.order,
          heldSequenceNumbers: acceptedSequenceNumbers,
          deliveredSequenceNumbers: action.order === "reverse"
            ? acceptedSequenceNumbers.toReversed()
            : acceptedSequenceNumbers,
        };
    });
    item.artifacts = [artifact(
      "seeded",
      String(index),
      item.documentId,
      { measured: {
        index: item.index,
        seed: item.seed,
        subSeed: item.subSeed,
        template: item.template,
        roles: item.roles,
        actions: item.actions,
        documentId: item.documentId,
        instanceIds: item.instanceIds,
        authorCoverage: item.authorCoverage,
        checkpoints: item.checkpoints,
        identityMapping: item.identityMapping,
        summaries: item.summaries,
        reloads: item.reloads,
        schemaTransitions: item.schemaTransitions,
        transactions: item.transactions,
        localBranches: item.localBranches,
        undoRedo: item.undoRedo,
        evidence: item.evidence,
      }, raw: {
        gates: rawGates().raw.gates,
        checkpoints: structuredClone(item.checkpoints),
        eventTrace: item.checkpoints.flatMap(({ observations }) =>
          observations.flatMap(({ commits }) => commits ?? [])),
        lifecycle: structuredClone(item.undoRedo),
        sequencedHistory: [
          { revision: `${prefix}-default`, kind: "Default" },
          { revision: `${prefix}-undo`, kind: "Undo" },
          { revision: `${prefix}-redo`, kind: "Redo" },
        ],
        acceptedOperations: [
          acceptedOperation(`${prefix}-default`, 1, `${prefix}-${lifecycleAuthor}`),
          acceptedOperation(`${prefix}-undo`, 2, `${prefix}-${lifecycleAuthor}`),
          acceptedOperation(`${prefix}-redo`, 3, `${prefix}-${lifecycleAuthor}`),
          ...schedule.actions.flatMap((action, actionIndex) =>
            action.type === "transaction" && action.result !== "abort"
              ? [{
                  operationId:
                    `revision:${prefix}-${action.author}-origin:${(index + 1) * 1000 + actionIndex}`,
                  clientId: `${prefix}-${action.author}-client`,
                  clientSequenceNumber: 10 + actionIndex,
                  outerSequenceNumber: index + 1,
                  commits: [{
                    revision: (index + 1) * 1000 + actionIndex,
                    originatorId: `${prefix}-${action.author}-origin`,
                    changeset: [{
                      marker: scenarios.transactionMarkers(action.edits)[0],
                    }],
                  }],
                }]
              : []),
          ...(() => {
            const branchEdit = schedule.actions.findLast(
              ({ type }) => type === "branch-edit",
            );
            const branchAuthor = branchEdit?.author;
            if (branchEdit === undefined || branchAuthor === undefined) return [];
            return [{
              operationId: `revision:${prefix}-${branchAuthor}-origin:9999`,
              clientId: `${prefix}-${branchAuthor}-client`,
              clientSequenceNumber: 99,
              outerSequenceNumber: 99,
              commits: [{
                revision: 9999,
                originatorId: `${prefix}-${branchAuthor}-origin`,
                changeset: [{ marker: branchEdit.edit.value }],
              }],
            }];
          })(),
        ],
      } },
    )];
    return item;
  });
  for (const item of [...deterministic, ...seeded]) {
    item.profileDigest = loaded.profileDigest;
  }
  const reload = Object.fromEntries(implementations.map((writer, writerIndex) => [
    writer,
    Object.fromEntries(implementations.map((reader, readerIndex) => {
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        writer,
        reader,
        writerVersion: `${writer}-version`,
        loadedVersion: `${writer}-version`,
        readerInstanceId: `reload-${writer}-${reader}`,
        snapshotSequenceNumber: 30 + writerIndex,
        dataEditSequenceNumber: 40 + readerIndex,
        publicationSequenceNumber: 50 + writerIndex,
        replayWatermark: 60 + readerIndex,
        replayStartSequenceNumber: 30 + writerIndex,
        replayEvidence: reader === "upstream"
          ? "upstream-delta-storage"
          : "native-handshake",
        selectedSummaryRequests: [`${writer}-version`],
        ...(writer === "upstream" ? {
          summaryReferences: [
            { path: "/unchanged", handle: "/unchanged", kind: "tree", id: "reused-tree" },
            { path: "/schema", handle: "/schema", kind: "blob", id: "reused-blob" },
          ],
        } : {}),
        loaded: true,
        continuedEditing: true,
        scenarioId: "summary-tail",
        peerObservedEdit: true,
        pendingTreeCount: 0,
        inflightSubmissionCount: 0,
        wholeTree: { schemaId: "org.watershed.shared-tree.m1.Root" },
        documentId: `reload-${writer}`,
        writerVersionBeforeLoad: `${writer}-version`,
        writerVersionAfterLoad: `${writer}-version`,
        tailSequenceNumber: 55 + writerIndex,
        retained: {
          visible: { x: 3, y: 4 },
          detached: { x: 42, y: 7 },
          removed: [[0, 1, {
            type: "org.watershed.shared-tree.m1.Point",
            fields: {
              x: [{ type: "com.fluidframework.leaf.number", value: 42 }],
              y: [{ type: "com.fluidframework.leaf.number", value: 7 }],
            },
          }]],
          writerIdentity: {
            clientIds: [`${writer}-client`],
            originatorIds: [`${writer}-origin`],
            resubmissions: writer === "upstream" ? [] : [
              {
                referenceSequenceNumber: 30,
                revision: 1,
                originatorId: `${writer}-origin`,
                refresher: [1, 2],
              },
              {
                referenceSequenceNumber: 30,
                revision: 2,
                originatorId: `${writer}-origin`,
                refresher: [42, 2],
              },
            ],
          },
          upstreamSelectedVersion: `${writer}-version`,
          summaryConsumed: true,
        },
        continuationIdentity: {
          clientId: `${reader}-client`,
          referenceSequenceNumber: 60,
          revisions: [{ revision: 1, originatorId: `${reader}-origin` }],
        },
        artifacts: [],
      };
      item.artifacts = [artifact(
          "reload",
          `${writer}->${reader}`,
          `reload-${writer}`,
          {
            measured: reloadMeasuredPayload(item),
            ...(reader === "upstream" ? {} : {
              raw: {
                load: {
                  handshakes: [{
                    checkpointSequenceNumber: item.snapshotSequenceNumber,
                    summarySequenceNumber: item.snapshotSequenceNumber,
                    initialMessageSequenceNumbers: [
                      1,
                      item.snapshotSequenceNumber + 1,
                    ],
                  }],
                  repairRequests: [],
                },
              },
            }),
          },
        )];
      return [reader, item];
    })),
  ]));
  const mapReload = Object.fromEntries(implementations.map((writer, writerIndex) => [
    writer,
    Object.fromEntries(implementations.map((reader, readerIndex) => {
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "map",
        writer,
        reader,
        writerVersion: `${writer}-map-version`,
        loadedVersion: `${writer}-map-version`,
        readerInstanceId: `map-reload-${writer}-${reader}`,
        snapshotSequenceNumber: 70 + writerIndex,
        dataEditSequenceNumber: 80 + readerIndex,
        publicationSequenceNumber: 90 + writerIndex,
        replayWatermark: 100 + readerIndex,
        replayStartSequenceNumber: 70 + writerIndex,
        replayEvidence: reader === "upstream"
          ? "upstream-delta-storage"
          : "native-handshake",
        selectedSummaryRequests: [`${writer}-map-version`],
        scenarioId: "map-summary-tail-retained",
        loaded: true,
        tailObserved: true,
        continuedEditing: true,
        peerObservedEdit: true,
        deletedEntryAbsent: true,
        pendingTreeCount: 0,
        inflightSubmissionCount: 0,
        wholeTree: {
          kind: "object",
          schemaId: "org.watershed.shared-tree.m2.MapRoot",
          fields: [[
            "items",
            {
              kind: "map",
              schemaId: "org.watershed.shared-tree.m2.DynamicMap",
              entries: [
                ["", { kind: "string", value: "empty" }],
                ["123", { kind: "number", value: 123 }],
                ["__proto__", { kind: "null" }],
                ["tail", { kind: "string", value: "after-summary" }],
                ["水", { kind: "boolean", value: true }],
              ],
            },
          ]],
        },
        retained: {
          removed: [[0, 1, {
            type: "org.watershed.shared-tree.m2.Point",
            fields: {},
          }]],
          deletedKey: "deleted",
          summaryConsumed: true,
        },
        documentId: `map-reload-${writer}`,
        writerVersionBeforeLoad: `${writer}-map-version`,
        writerVersionAfterLoad: `${writer}-map-version`,
        tailSequenceNumber: 95 + writerIndex,
        continuationIdentity: {
          clientId: `${reader}-map-client`,
          referenceSequenceNumber: 100,
          revisions: [{ revision: 1, originatorId: `${reader}-map-origin` }],
        },
        artifacts: [],
      };
      item.artifacts = [artifact(
        "map-reload",
        `${writer}->${reader}`,
        item.documentId,
        {
          measured: reloadMeasuredPayload(item),
          ...(reader === "upstream" ? {} : {
            raw: {
              load: {
                handshakes: [{
                  checkpointSequenceNumber: item.snapshotSequenceNumber,
                  summarySequenceNumber: item.snapshotSequenceNumber,
                  initialMessageSequenceNumbers: [
                    1,
                    item.snapshotSequenceNumber + 1,
                  ],
                }],
                repairRequests: [],
              },
            },
          }),
        },
      )];
      return [reader, item];
    })),
  ]));
  const schemaCompatibility = implementations.map((target) => {
    const item = {
      runId: "current",
      profileDigest: loaded.profileDigest,
      target,
      protocolVersion: reference.version,
      skipped: false,
      observations: [{
        storedView: "v1",
        requestedView: "optional",
        documentId: `schema-compatibility-${target}`,
        instanceId: `schema-compatibility-${target}-instance`,
        compatibility: {
          canView: false,
          canUpgrade: true,
          isEquivalent: false,
        },
      }],
    };
    item.artifacts = [artifact(
      "schema-compatibility",
      target,
      item.observations[0].documentId,
      { result: structuredClone(item) },
    )];
    return item;
  });
  const schemaRaces = requiredSchemaRaceCells().map((cell, index) => {
    const documentId = `schema-race-${index}`;
    const instanceIds = Object.fromEntries(implementations.map((target) =>
      [target, `${documentId}-${target}`]));
    const losingAuthor = cell.order === "upgrade-first"
      ? cell.competitor
      : cell.upgrader;
    const pendingHistory = {
      pending: [{
        revision: 2,
        originatorId: `${cell.id}-origin-2`,
        changeset: {
          changeCount: cell.family === "schema-schema" ? 0 : 1,
          raw: "Changeset([])",
        },
      }],
    };
    const observation = cell.family === "upgrade-then-edit"
      ? {
        referenceSequenceNumbers: [70 + index, 71 + index],
        dependentEditRetained: true,
      }
      : {
        sequenceNumbers: [70 + index * 2, 71 + index * 2],
        referenceSequenceNumbers: [60 + index, 60 + index],
        submissions: [
          {
            outerSequenceNumber: 70 + index * 2,
            clientId: `${cell.id}-first`,
            referenceSequenceNumber: 60 + index,
            commits: [{
              revision: 1,
              originatorId: `${cell.id}-origin-1`,
              changeset: [{ schema: {} }],
            }],
          },
          {
            outerSequenceNumber: 71 + index * 2,
            clientId: `${cell.id}-second`,
            referenceSequenceNumber: 60 + index,
            commits: [{
              revision: 2,
              originatorId: `${cell.id}-origin-2`,
              changeset: [{ data: {} }],
            }],
          },
        ],
        losingAuthor,
        losingSubmission: {
          outerSequenceNumber: 71 + index * 2,
          commits: [{
            revision: 2,
            originatorId: `${cell.id}-origin-2`,
            changeset: [{ schema: { old: {}, new: {} } }],
          }],
        },
        ...(cell.family === "schema-schema"
          ? {
            originalPending: {
              revision: 2,
              originatorId: `${cell.id}-origin-2`,
              changeset: {
                changeCount: 1,
                raw: [{ schema: { old: {}, new: {} } }],
              },
            },
            reconciledPending: pendingHistory.pending[0],
          }
          : {}),
        rollback: {
          label: "loser-before-ack",
          stage: "intermediate",
          observations: implementations.map((implementation) => ({
            implementation,
            instanceId: instanceIds[implementation],
            sequenceNumber: 70 + index * 2,
            pendingTreeCount: implementation === losingAuthor ? 1 : 0,
            inflightSubmissionCount: implementation === losingAuthor ? 1 : 0,
            wholeTree: { schemaId: "org.watershed.shared-tree.m4.Root" },
            events: [],
            history: implementation === losingAuthor ? pendingHistory : { pending: [] },
          })),
        },
        notifications: Object.fromEntries(implementations.map((implementation) => [
          implementation,
          {
            schema: [{ kind: "schema", local: implementation === cell.upgrader }],
            data: cell.family === "schema-data"
              ? [{ kind: "data", local: implementation === cell.competitor }]
              : [],
          },
        ])),
        intermediateRollback: cell.family === "schema-schema",
        oldViewRejected: true,
        documentHealthy: true,
      };
    const item = {
      ...cell,
      runId: "current",
      profileDigest: loaded.profileDigest,
      documentId,
      instanceIds,
      skipped: false,
      observations: [observation],
    };
    item.artifacts = [artifact("schema-races", cell.id, documentId, {
      result: structuredClone(item),
    })];
    return item;
  });
  const schemaReconnect = implementations.map((target) => {
    const item = {
      runId: "current",
      profileDigest: loaded.profileDigest,
      target,
      skipped: false,
      observations: [
      {
        caseId: "upgrade-unacknowledged",
        documentId: `schema-reconnect-${target}-unacknowledged`,
        instanceId: `schema-reconnect-${target}-unacknowledged-instance`,
        acceptedBeforeDrop: false,
        acceptedSequenceNumber: null,
        pendingTreeCount: 2,
        originalRevisions: ["upgrade", "data"],
        originalOperations: [
          {
            revision: "upgrade",
            originatorId: target,
            payload: [{ schema: { old: {}, new: { upgraded: true } } }],
          },
          {
            revision: "data",
            originatorId: target,
            payload: [{ data: { path: ["score"], value: 81 } }],
          },
        ],
        acceptedCommits: [
          {
            revision: 1,
            originatorId: target,
            kinds: ["schema"],
            changeset: [{ schema: { old: {}, new: { upgraded: true } } }],
          },
          {
            revision: 2,
            originatorId: target,
            kinds: ["data"],
            changeset: [{ data: { path: ["score"], value: 81 } }],
          },
        ],
        acceptedMappings: [
          { originalRevision: "upgrade", acceptedRevision: 1 },
          { originalRevision: "data", acceptedRevision: 2 },
        ],
        orderedReplay: true,
        exactlyOnce: true,
        allClientsObservedDependentData: true,
        pending: { history: { pending: [{}, {}] } },
      },
      {
        caseId: "upgrade-accepted-before-drop",
        documentId: `schema-reconnect-${target}-accepted`,
        instanceId: `schema-reconnect-${target}-accepted-instance`,
        acceptedBeforeDrop: true,
        acceptedSequenceNumber: 80,
        pendingTreeCount: 2,
        originalRevisions: ["upgrade", "data"],
        originalOperations: [
          {
            revision: "upgrade",
            originatorId: target,
            payload: [{ schema: { old: {}, new: { upgraded: true } } }],
          },
          {
            revision: "data",
            originatorId: target,
            payload: [{ data: { path: ["score"], value: 82 } }],
          },
        ],
        acceptedCommits: [
          {
            revision: 1,
            originatorId: target,
            kinds: ["schema"],
            changeset: [{ schema: { old: {}, new: { upgraded: true } } }],
          },
          {
            revision: 2,
            originatorId: target,
            kinds: ["data"],
            changeset: [{ data: { path: ["score"], value: 82 } }],
          },
        ],
        acceptedMappings: [
          { originalRevision: "upgrade", acceptedRevision: 1 },
          { originalRevision: "data", acceptedRevision: 2 },
        ],
        orderedReplay: true,
        exactlyOnce: true,
        allClientsObservedDependentData: true,
        pending: { history: { pending: [{}, {}] } },
      },
      ],
      artifacts: [],
    };
    item.artifacts = item.observations.map((observation) => artifact(
      "schema-reconnect",
      `${target}:${observation.caseId}`,
      observation.documentId,
      { result: structuredClone(observation) },
    ));
    return item;
  });
  const schemaReloadMatrix = Object.fromEntries(implementations.map((writer) => [
    writer,
    Object.fromEntries(implementations.map((reader) => {
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        writer,
        reader,
        skipped: false,
        observations: [{
          compatibility: {
            canView: true,
            canUpgrade: false,
            isEquivalent: true,
          },
          openedView: "optional",
          continuedEditing: true,
          peerObservedEdit: true,
          summaryConsumed: true,
          replayedTail: true,
          retainedPeer: true,
          pendingSummaryUsedSequencedSchema: true,
          pendingSummaryVersion: `${writer}-baseline-version`,
          pendingSummaryPublication: {
            version: `${writer}-baseline-version`,
            snapshotSequenceNumber: 90,
            publicationSequenceNumber: 91,
          },
          pendingPublicationVerification: {
            checkpoint: {
              wholeTree: { value: { title: `retained-${writer}` } },
              history: { storedSchema: {} },
            },
            load: {
              selectedSummaryRequests: [`${writer}-baseline-version`],
            },
          },
          captureSequencedCheckpoint: {
            wholeTree: { value: { title: `retained-${writer}` } },
            history: { storedSchema: {} },
          },
          pendingSummaryReferenceSequenceNumber: 90,
          pendingSummaryCapture: {
            sequenceNumber: 90,
            schema: { content: "{}" },
            forest: [{ content: "{}" }],
          },
          pendingSummaryInitialCapture: {
            sequenceNumber: 90,
            schema: {
              content: writer === "upstream"
                ? "{\"upgraded\":true}"
                : "{}",
            },
            forest: [{ content: "{}" }],
          },
          pendingSummaryCaptureSourceBehavior: writer === "upstream"
            ? "upstream-optimistic-encoder-retained-future-state"
            : "stable-reference",
          captureEncoderReference: {
            sequenceNumber: 90,
            schema: { content: "{}" },
            forest: [{ content: "{}" }],
          },
          retainedEncoderReference: {
            sequenceNumber: 90,
            schema: { content: "{}" },
            forest: [{ content: "{}" }],
          },
          sequencedEncoderReference: {
            sequenceNumber: 91,
            schema: { content: "{\"upgraded\":true}" },
            forest: [{ content: "{\"schema\":\"upgraded\"}" }],
          },
          pendingSummaryBinding: {
            schema: "sequenced-at-capture",
            forest: "sequenced-at-capture",
            captureSequenceNumber: 90,
            upgradeSequenceNumber: 91,
          },
          upgradedSummaryVersion: `${writer}-pending-version`,
          schemaUpgradeSequenceNumber: 91,
          snapshotSequenceNumber: 92,
          acceptedUpgrade: {
            outerSequenceNumber: 91,
            commits: [{
              revision: "upgrade",
              originatorId: `${writer}-origin`,
              changeset: [{ schema: { old: {}, new: { upgraded: true } } }],
            }],
          },
          sequencedWriterCheckpoint: {
            sequenceNumber: 91,
            pendingTreeCount: 0,
          },
          retainedPeerAuthor: writer === "upstream" ? "javascript" : "upstream",
          retainedPeerCheckpoint: {
            history: {
              pending: [{
                revision: "retained-peer",
                originatorId: `${writer}-peer-origin`,
                changeset: {
                  changeCount: 1,
                  raw: [{
                    data: {
                      path: ["title"],
                      value: `retained-${writer}`,
                    },
                  }],
                },
              }],
            },
          },
          acceptedRetainedPeer: {
            outerSequenceNumber: 90,
            commits: [{
              revision: "retained-peer",
              originatorId: `${writer}-peer-origin`,
              changeset: [{
                data: { path: ["title"], value: `retained-${writer}` },
              }],
            }],
          },
          pendingWriterInstanceId: `${writer}-pending-writer`,
          pendingWriterCheckpoint: {
            history: {
              pending: [{
                revision: "upgrade",
                originatorId: `${writer}-origin`,
                changeset: {
                  changeCount: 1,
                  raw: { changes: [{ type: "schema" }] },
                },
              }],
            },
          },
          pendingStoredState: {
            version: `${writer}-baseline-version`,
            rootTreeId: `${writer}-root-tree`,
            treeIds: [`${writer}-root-tree`, `${writer}-schema-tree`],
            blobIds: [
              `${writer}-schema-blob`,
              `${writer}-forest-blob`,
            ],
            schema: {
              path: ".app/.channels/A/.channels/_C/indexes/Schema/SchemaString",
              id: `${writer}-schema-blob`,
              byteLength: 2,
              hash: "a".repeat(64),
              content: "{}",
            },
            forest: {
              path: ".app/.channels/A/.channels/_C/indexes/Forest",
              treeId: `${writer}-schema-tree`,
              blobs: [{
                path: ".app/.channels/A/.channels/_C/indexes/Forest/String",
                id: `${writer}-forest-blob`,
                byteLength: 2,
                hash: "b".repeat(64),
                content: "{}",
              }],
            },
          },
          upgradedStoredState: {
            version: `${writer}-pending-version`,
            rootTreeId: `${writer}-tree`,
            treeIds: [`${writer}-tree`],
            blobIds: [
              `${writer}-upgraded-schema-blob`,
              `${writer}-upgraded-forest-blob`,
            ],
              schema: {
                id: `${writer}-upgraded-schema-blob`,
                content: "{\"upgraded\":true}",
              },
              forest: {
              blobs: [{
                id: `${writer}-upgraded-forest-blob`,
                content: `{"title":"retained-${writer}"}`,
              }],
            },
          },
          summaryKind: "post-upgrade",
          beforeContinuation: {
            history: {
              pending: [],
              trunk: [
                {
                  revision: "retained-peer",
                  changeset: {
                    changeCount: 1,
                    raw: {
                      changes: [{
                        type: "data",
                        innerChange: {
                          path: ["title"],
                          value: `retained-${writer}`,
                        },
                      }],
                    },
                  },
                },
                {
                  revision: "upgrade",
                  changeset: {
                    changeCount: 1,
                    raw: {
                      changes: [{
                        type: "schema",
                        innerChange: {
                          schema: { old: {}, new: { upgraded: true } },
                        },
                      }],
                    },
                  },
                },
              ],
            },
            wholeTree: {
              value: {
                fields: [[
                  "title",
                  { kind: "string", value: `retained-${writer}` },
                ]],
              },
            },
          },
          freshLoadCheckpoint: {
            history: {
              pending: [],
              trunk: [
                {
                  revision: "retained-peer",
                  changeset: {
                    changeCount: 1,
                    raw: {
                      changes: [{
                        type: "data",
                        innerChange: {
                          path: ["title"],
                          value: `retained-${writer}`,
                        },
                      }],
                    },
                  },
                },
                {
                  revision: "upgrade",
                  changeset: {
                    changeCount: 1,
                    raw: {
                      changes: [{
                        type: "schema",
                        innerChange: {
                          schema: { old: {}, new: { upgraded: true } },
                        },
                      }],
                    },
                  },
                },
              ],
            },
          },
          documentId: `schema-reload-${writer}`,
          loadedVersion: `${writer}-pending-version`,
          selectedSummaryRequests: [`${writer}-pending-version`],
          selectedSummaryTreeId: `${writer}-tree`,
          selectedTreeRequests: [`${writer}-tree`],
          selectedBlobRequests: reader === "upstream"
            ? [{
              id: `${writer}-upgraded-schema-blob`,
              byteLength: 100,
              hash: "b".repeat(64),
            }]
            : [`${writer}-upgraded-schema-blob`],
          replayStartSequenceNumber: 90,
          replayWatermark: 92,
          replayEvidence: reader === "upstream"
            ? "upstream-delta-storage"
            : "native-handshake",
          readerInstanceId: `${writer}-${reader}-schema-reader`,
        }],
        artifacts: [],
      };
      item.artifacts = [artifact(
        "schema-reload",
        `${writer}-${reader}`,
        `schema-reload-${writer}`,
        {
          result: Object.fromEntries(Object.entries(item)
            .filter(([name]) => name !== "artifacts")),
        },
      )];
      return [reader, item];
    })),
  ]));
  const schemaTailReloadMatrix = structuredClone(schemaReloadMatrix);
  for (const [writer, row] of Object.entries(schemaTailReloadMatrix)) {
    for (const [reader, item] of Object.entries(row)) {
      const observation = item.observations[0];
      observation.loadedVersion = observation.pendingSummaryVersion;
      observation.summaryKind = "earlier-summary-upgrade-tail";
      observation.snapshotSequenceNumber = 90;
      observation.publicationSequenceNumber = 91;
      observation.dataEditSequenceNumber = 90;
      observation.replayStartSequenceNumber = 90;
      observation.selectedSummaryRequests = [observation.loadedVersion];
      observation.selectedSummaryTreeId = observation.pendingStoredState.rootTreeId;
      observation.selectedTreeRequests = [observation.pendingStoredState.rootTreeId];
      observation.selectedBlobRequests = [observation.pendingStoredState.schema.id];
      item.artifacts = [artifact(
        "schema-tail-reload",
        `${writer}-${reader}`,
        observation.documentId,
        {
          result: Object.fromEntries(Object.entries(item)
            .filter(([name]) => name !== "artifacts")),
        },
      )];
    }
  }
  const arrayPoint = (label, x) => ({
    kind: "object",
    schemaId: "org.watershed.shared-tree.m3.Point",
    fields: [
      ["label", { kind: "string", value: label }],
      ["x", { kind: "number", value: x }],
    ],
  });
  const removedArrayPoint = () => ({
    type: "org.watershed.shared-tree.m3.Point",
    fields: {
      label: [{ type: "com.fluidframework.leaf.string", value: "deleted" }],
      x: [{ type: "com.fluidframework.leaf.number", value: 9 }],
    },
  });
  const array = (schemaId, elements) => ({ kind: "array", schemaId, elements });
  const arrayTree = (writer, continuation) => ({
    present: true,
    value: {
      kind: "object",
      schemaId: "org.watershed.shared-tree.m3.Root",
      fields: [
        ["byKey", {
          kind: "map",
          schemaId: "org.watershed.shared-tree.m3.ArrayMap",
          entries: [
            ["", array("org.watershed.shared-tree.m3.Items", [])],
            ["0", array("org.watershed.shared-tree.m3.Items", [
              arrayPoint("numeric", 0),
            ])],
          ],
        }],
        ["left", array("org.watershed.shared-tree.m3.Items", [
          ...(continuation ? [arrayPoint(continuation, 42)] : []),
          arrayPoint("duplicate", 1),
          arrayPoint("duplicate", 1),
          array("org.watershed.shared-tree.m3.Items", [arrayPoint("nested", 2)]),
        ])],
        ["narrow", array("org.watershed.shared-tree.m3.Points", [])],
        ["right", array("org.watershed.shared-tree.m3.Items", [
          {
            kind: "map",
            schemaId: "org.watershed.shared-tree.m3.ArrayMap",
            entries: [["inside", arrayPoint("map-child", 3)]],
          },
          ...(continuation ? [] : [arrayPoint("moved", 4)]),
          arrayPoint(`after-summary-${writer}`, 7),
        ])],
      ],
    },
  });
  const arrayReload = Object.fromEntries(implementations.map((writer, writerIndex) => [
    writer,
    Object.fromEntries(implementations.map((reader, readerIndex) => {
      const continuation = `${writer}-${reader}-continuation`;
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "array",
        writer,
        reader,
        writerVersion: `${writer}-array-version`,
        loadedVersion: `${writer}-array-version`,
        readerInstanceId: `array-reload-${writer}-${reader}`,
        snapshotSequenceNumber: 110 + writerIndex,
        dataEditSequenceNumber: 120 + writerIndex,
        publicationSequenceNumber: 130 + writerIndex,
        tailSequenceNumber: 140 + writerIndex,
        replayWatermark: 150 + readerIndex,
        replayStartSequenceNumber: 110 + writerIndex,
        replayEvidence: reader === "upstream"
          ? "upstream-delta-storage"
          : "native-handshake",
        selectedSummaryRequests: [`${writer}-array-version`],
        scenarioId: "array-summary-tail-retained",
        loaded: true,
        tailObserved: true,
        continuedEditing: true,
        peerObservedEdit: true,
        pendingTreeCount: 0,
        inflightSubmissionCount: 0,
        wholeTree: arrayTree(writer),
        continuationTree: arrayTree(writer, continuation),
        peerWholeTree: arrayTree(writer, continuation),
        continuationLabel: continuation,
        retained: {
          removed: [[0, 1, removedArrayPoint()]],
          reader,
          readerInstanceId: `array-reload-${writer}-${reader}`,
          source: reader === "upstream"
            ? "upstream-runtime-and-wire"
            : "native-runtime-snapshot",
          loadedVersion: `${writer}-array-version`,
          snapshotSequenceNumber: 110 + writerIndex,
          sequenceNumber: 110 + writerIndex,
          selectedVersion: `${writer}-array-version`,
          history: [{
            revision: 1,
            originatorId: `${reader}-array-origin`,
            changes: [{
              moveOut: { id: 0 },
              moveIn: { id: 0 },
            }],
          }],
          moveIdentity: {
            revision: 1,
            originatorId: `${reader}-array-origin`,
            moveOut: [{ id: 0, revision: 1 }],
            moveIn: [{ id: 0, revision: 1 }],
          },
          childEditObserved: true,
          summaryConsumed: true,
        },
        continuationIdentity: {
          clientId: `${reader}-array-client`,
          referenceSequenceNumber: 150,
          revisions: [{ revision: 1, originatorId: `${reader}-array-origin` }],
        },
        documentId: `array-reload-${writer}`,
        writerVersionBeforeLoad: `${writer}-array-version`,
        writerVersionAfterLoad: `${writer}-array-version`,
        artifacts: [],
      };
      item.artifacts = [artifact(
        "array-reload",
        `${writer}->${reader}`,
        item.documentId,
        {
          measured: reloadMeasuredPayload(item),
          ...(reader === "upstream" ? {} : {
            raw: {
              load: {
                handshakes: [{
                  checkpointSequenceNumber: item.snapshotSequenceNumber,
                  summarySequenceNumber: item.snapshotSequenceNumber,
                  initialMessageSequenceNumbers: [
                    1,
                    item.snapshotSequenceNumber + 1,
                  ],
                }],
                repairRequests: [],
              },
            },
          }),
        },
      )];
      return [reader, item];
    })),
  ]));
  const identifierFields = {
    pairs: identifierPairCells().map((cell) => {
      const documentId = `identifier-${cell.id}`;
      const item = {
        ...cell,
        runId: "current",
        profileDigest: loaded.profileDigest,
        documentId,
        passed: true,
        skipped: false,
        authors: Object.fromEntries(cell.authors.map((author) => [author, {
          defaultId: `${author}-generated`,
          explicitId: "shared-custom-id",
          peerObserved: true,
          constraintsUseNodeIdentity: true,
          movedWithinArray: true,
          movedBetweenArrays: true,
          equalIdReplacementChangedReference: true,
        }])),
        artifacts: [],
      };
      item.artifacts = [artifact("identifier-fields", item.id, documentId, {
        measured: {
          authors: item.authors,
          passed: true,
          skipped: false,
        },
      })];
      return item;
    }),
    failures: failures
      .filter(({ caseId }) => [
        "missing-allocation",
        "wrong-originator",
        "corrupt-numeric-identifier",
        "negative-originatorless-summary",
      ].includes(caseId))
      .map((item) => ({
        caseId: item.caseId,
        target: item.target,
        runId: item.runId,
        profileDigest: item.profileDigest,
        documentId: item.documentId,
        outcome: item.outcome,
        failureObserved: true,
        partialReadinessObserved: false,
        partialMutationObserved: false,
        typedError: item.typedError,
        artifacts: [artifact(
          "identifier-refusal",
          `${item.caseId}:${item.target}`,
          item.documentId,
        )],
      })),
  };
  const identifierReloadMatrix = Object.fromEntries(implementations.map((writer) => [
    writer,
    Object.fromEntries(implementations.map((reader) => {
      const documentId = `${writer}-identifier-document`;
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "identifier",
        writer,
        reader,
        writerVersion: `${writer}-identifier-version`,
        loadedVersion: `${writer}-identifier-version`,
        readerInstanceId: `${writer}-${reader}-identifier-reader`,
        scenarioId: "identifier-summary-postload",
        loaded: true,
        writerAuthored: {
          defaultId: `${writer}-generated`,
          explicitId: "shared-custom-id",
        },
        postLoadAuthored: {
          author: reader,
          id: `${writer}-${reader}-generated`,
          originatorId: `${reader}-originator`,
          allocationRange: {
            sessionId: `${reader}-session`,
            ids: { first: 0, count: 1 },
          },
        },
        peerObservation: {
          implementation: "upstream",
          id: `${writer}-${reader}-generated`,
          observed: true,
        },
        pendingTreeCount: 0,
        inflightSubmissionCount: 0,
        documentId,
        artifacts: [],
      };
      item.artifacts = [artifact(
        "identifier-reload",
        `${writer}->${reader}`,
        documentId,
        {
          measured: {
            writerAuthored: item.writerAuthored,
            postLoadAuthored: item.postLoadAuthored,
            peerObservation: item.peerObservation,
          },
        },
      )];
      return [reader, item];
    })),
  ]));
  const transactionCallbacks = {
    pairs: transactionPairCells().map((cell) => {
      const documentId = `transaction-${cell.id}`;
      const item = {
        ...cell,
        runId: "current",
        profileDigest: loaded.profileDigest,
        documentId,
        passed: true,
        skipped: false,
        authors: Object.fromEntries(cell.authors.map((author) => [author, {
          commit: {
            outcome: "committed",
            callbackObservedEdits: true,
            nestedScopes: 1,
            nestedOutcome: "committed",
            editsApplied: 2,
            commitRevision: `${author}-revision`,
            outboundCount: 1,
            acceptedCommitCount: 1,
            localEventCount: 1,
            peerObservedAtomically: true,
          },
          abort: {
            outcome: "aborted",
            callbackObservedEdits: true,
            editsApplied: 1,
            commitRevision: null,
            outboundCount: 0,
            acceptedCommitCount: 0,
            localEventCount: 0,
            treeUnchanged: true,
            peerObserved: false,
          },
          movedWithinArray: true,
          movedBetweenArrays: true,
        }])),
        artifacts: [],
      };
      item.artifacts = [artifact("transaction-callbacks", item.id, documentId, {
        measured: { authors: item.authors, passed: true, skipped: false },
      })];
      return item;
    }),
  };
  const transactionConstraints = transactionConstraintCells().map((cell) => {
    const documentId = `transaction-constraint-${cell.id}`;
    const applied = cell.order === "transaction-first";
    const item = {
      ...cell,
      runId: "current",
      profileDigest: loaded.profileDigest,
      documentId,
      passed: true,
      skipped: false,
      transactionApplied: applied,
      constraintViolated: !applied,
      converged: true,
      sequenced: (applied
        ? [cell.author, cell.remover]
        : [cell.remover, cell.author]).map((author, index) => ({
        author,
        sequenceNumber: 20 + index,
      })),
      artifacts: [],
    };
    item.artifacts = [artifact("transaction-constraint", item.id, documentId, {
      measured: {
        transactionApplied: item.transactionApplied,
        constraintViolated: item.constraintViolated,
        converged: item.converged,
        sequenced: item.sequenced,
      },
    })];
    return item;
  });
  const transactionReconnect = implementations.slice(1).flatMap((target) =>
    transactionCaseIds.map((caseId, index) => {
      const subject = `${target}:${caseId}`;
      const documentId = `transaction-reconnect-${subject}`;
      return {
        target,
        caseId,
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "fluid-3.1.0-fixed-object",
        documentId,
        passed: true,
        skipped: false,
        evidence: {
          sequenceNumber: 24,
          clientId: `${target}-${caseId}`,
          pendingTreeCount: 0,
          transaction: {
            committed: {
              outcome: "committed",
              outboundCount: 1,
              localEventCount: 1,
              nestedScopes: 1,
              editsApplied: 2,
              commitRevision: `${target}-transaction-revision`,
            },
            aborted: {
              outcome: "aborted",
              outboundCount: 0,
              localEventCount: 0,
              commitRevision: null,
            },
            pendingTreeCountWhileHeld: 1,
            resubmittedCommitCount: 1,
            peerObserved: true,
            abortPeerObserved: false,
          },
          checkpoints: ["held", "reconnected"].map((label) => ({
            label,
            sequenceNumber: 24,
            clientId: `${target}-${caseId}`,
            pendingTreeCount: 0,
            values: {},
            events: [],
          })),
          submissions: [{
            sequenceNumber: 24,
            batchId: `${target}-transaction-${index}`,
            revision: index,
            originatorId: target,
          }],
          artifacts: [artifact("transaction-reconnect", subject, documentId)],
        },
      };
    }));
  const transactionReloadMatrix = Object.fromEntries(implementations.map((writer) => [
    writer,
    Object.fromEntries(implementations.map((reader) => {
      const documentId = `${writer}-transaction-document`;
      const item = {
        runId: "current",
        profileDigest: loaded.profileDigest,
        profile: "array",
        writer,
        reader,
        writerVersion: `${writer}-transaction-version`,
        loadedVersion: `${writer}-transaction-version`,
        readerInstanceId: `${writer}-${reader}-transaction-reader`,
        scenarioId: "transaction-summary-postload",
        loaded: true,
        historyVerified: true,
        historyEvidence: {
          trunkCount: 3,
          pendingCount: 0,
          retainedCount: 0,
          composedCommitCount: 1,
          partialCommitCount: 0,
        },
        nodeIdentityVerified: true,
        constrainedNode: {
          field: "left",
          index: 0,
          label: "anchor",
          value: { kind: "object", fields: [["label", { value: "anchor" }]] },
        },
        writerAuthored: {
          outcome: "committed",
          outboundCount: 1,
          labels: [`${writer}-reload-a`, `${writer}-reload-b`],
        },
        postLoadAuthored: {
          author: reader,
          outcome: "committed",
          label: `${writer}-${reader}-postload`,
          outboundCount: 1,
          editsApplied: 2,
          nestedScopes: 1,
          sequencedCommitCount: 1,
          originatorId: `${reader}-originator`,
        },
        peerObservation: {
          implementation: "upstream",
          label: `${writer}-${reader}-postload`,
          observed: true,
        },
        pendingTreeCount: 0,
        inflightSubmissionCount: 0,
        documentId,
        artifacts: [],
      };
      item.artifacts = [artifact(
        "transaction-reload",
        `${writer}->${reader}`,
        documentId,
        {
          measured: {
            writerAuthored: item.writerAuthored,
            postLoadAuthored: item.postLoadAuthored,
            peerObservation: item.peerObservation,
          },
        },
      )];
      return [reader, item];
    })),
  ]));
  const undoCommitEvents = (local) => [
    ...["Default", "Undo", "Redo"].map((kind, index) => ({
      type: "commit",
      kind,
      local,
      factoryAvailable: local,
      handleAcquired: local,
      eventId: index + 1,
      actionId: `event-${index + 1}`,
      revision: `${kind.toLowerCase()}-revision`,
    })),
    ...["Default", "Undo", "Redo"].map((kind, index) => ({
      type: "settlement",
      kind,
      outcome: "FullyApplied",
      eventId: index + 1,
      actionId: `event-${index + 1}`,
      revision: `${kind.toLowerCase()}-revision`,
    })),
  ];
  const undoRedoConcurrent = [
    ["javascript", "upstream"],
    ["erlang", "upstream"],
    ["javascript", "erlang"],
  ].flatMap((authors) => ["object", "map", "array", "move", "transaction"]
    .flatMap((fieldKind) => ["a-first", "b-first"].map((order) => {
      const id = `undo-redo:${authors.join("<->")}:${fieldKind}:${order}`;
      const expectedSnapshots = {
        authored: { phase: "authored", edit: true, peer: false },
        concurrent: { phase: "concurrent", edit: true, peer: true },
        undone: { phase: "undone", edit: false, peer: true },
        redone: { phase: "redone", edit: true, peer: true },
      };
      const item = {
        id,
        authors,
        fieldKind,
        order,
        runId: "current",
        profileDigest: loaded.profileDigest,
        documentId: `document-${id}`,
        snapshots: structuredClone(expectedSnapshots),
        expectedSnapshots,
        localKinds: ["Default", "Undo", "Redo"],
        factoryAvailability: [true, true, true],
        handleStatuses: ["Valid", "Disposed", "Disposed"],
        settlements: ["FullyApplied", "FullyApplied", "FullyApplied"],
        authoredCounts: [1, 1, 1],
        outboundCounts: [1, 1, 1],
        remoteFactoryAvailable: false,
        finalTree: structuredClone(expectedSnapshots.redone),
        passed: true,
        failed: false,
        skipped: false,
        error: null,
        artifacts: [],
      };
      item.artifacts = [artifact("undo-redo", id, item.documentId, {
        measured: reloadMeasuredPayload(item),
        raw: {
          checkpoints: Object.fromEntries(Object.entries(item.snapshots)
            .map(([phase, wholeTree]) => [phase, { wholeTree }])),
          eventTrace: {
            [authors[0]]: undoCommitEvents(true),
            [authors[1]]: [
              {
                type: "commit",
                kind: "Default",
                local: true,
                factoryAvailable: true,
                handleAcquired: true,
              },
              ...undoCommitEvents(false).filter(({ type }) => type === "commit"),
            ],
            [implementations.find((value) => !authors.includes(value))]: [],
          },
          lifecycle: [
            {
              type: "retain",
              name: "edit",
              result: {
                name: "edit",
                kind: "Default",
                factoryAvailable: true,
                status: "Valid",
                eventId: 1,
                actionId: "event-1",
                revision: "default-revision",
                outboundRecords: [outboundRecord("default-revision", 1)],
              },
            },
            {
              type: "undo",
              name: "edit",
              result: {
                name: "edit",
                authoredKind: "Undo",
                status: "Disposed",
                settlement: "Pending",
                authoredCount: 1,
                outboundCount: 1,
                authoredEventIds: [2],
                submittedRevisions: ["undo-revision"],
                outboundRecords: [outboundRecord("undo-revision", 2)],
              },
            },
            {
              type: "retain",
              name: "undo",
              result: {
                name: "undo",
                kind: "Undo",
                factoryAvailable: true,
                status: "Valid",
                eventId: 2,
                actionId: "event-2",
                revision: "undo-revision",
                outboundRecords: [outboundRecord("undo-revision", 2)],
              },
            },
            {
              type: "redo",
              name: "undo",
              result: {
                name: "undo",
                authoredKind: "Redo",
                status: "Disposed",
                settlement: "Pending",
                authoredCount: 1,
                outboundCount: 1,
                authoredEventIds: [3],
                submittedRevisions: ["redo-revision"],
                outboundRecords: [outboundRecord("redo-revision", 3)],
              },
            },
          ],
          sequencedHistory: [
            { revision: "default-revision", kind: "Default" },
            { revision: "undo-revision", kind: "Undo" },
            { revision: "redo-revision", kind: "Redo" },
          ],
          acceptedOperations: [
            acceptedOperation("default-revision", 1),
            acceptedOperation("undo-revision", 2),
            acceptedOperation("redo-revision", 3),
          ],
          handleNames: ["edit", "undo"],
        },
      })];
      return item;
    })));
  const undoRedoKinds = {
    implementations: implementations.map((implementation) => {
      let source = undoRedoConcurrent.find(
        ({ authors }) => authors[0] === implementation,
      );
      if (source === undefined) {
        const id = `undo-redo-kind-source:${implementation}`;
        const documentId = `document-${id}`;
        const peer = implementations.find((value) => value !== implementation);
        const expectedSnapshots = {
          authored: { title: `${implementation}-edit` },
          concurrent: { title: `${implementation}-peer` },
          undone: { title: `${implementation}-undo` },
          redone: { title: `${implementation}-redo` },
        };
        const sourceItem = {
          id,
          authors: [implementation, peer],
          fieldKind: "object",
          order: "a-first",
          snapshots: structuredClone(expectedSnapshots),
          expectedSnapshots,
          localKinds: ["Default", "Undo", "Redo"],
          factoryAvailability: [true, true, true],
          handleStatuses: ["Valid", "Disposed", "Disposed"],
          settlements: ["FullyApplied", "FullyApplied", "FullyApplied"],
          authoredCounts: [1, 1, 1],
          outboundCounts: [1, 1, 1],
          remoteFactoryAvailable: false,
          finalTree: structuredClone(expectedSnapshots.redone),
        };
        source = {
          id,
          expectedSnapshots,
          artifacts: [artifact("undo-redo", id, documentId, {
            measured: sourceItem,
            raw: {
              checkpoints: Object.fromEntries(
                Object.entries(expectedSnapshots).map(([phase, wholeTree]) =>
                  [phase, { wholeTree }]),
              ),
              eventTrace: {
                [implementation]: undoCommitEvents(true),
                [peer]: undoCommitEvents(false).filter(
                  ({ type }) => type === "commit",
                ),
              },
              lifecycle: [
                {
                  type: "retain",
                  name: "edit",
                  result: {
                    kind: "Default",
                    status: "Valid",
                    eventId: 1,
                    actionId: "event-1",
                    revision: "default-revision",
                    outboundRecords: [outboundRecord("default-revision", 1)],
                  },
                },
                {
                  type: "undo",
                  name: "edit",
                  result: {
                    authoredKind: "Undo",
                    status: "Disposed",
                    authoredCount: 1,
                    outboundCount: 1,
                    authoredEventIds: [2],
                    submittedRevisions: ["undo-revision"],
                    outboundRecords: [outboundRecord("undo-revision", 2)],
                  },
                },
                {
                  type: "retain",
                  name: "undo",
                  result: {
                    kind: "Undo",
                    status: "Valid",
                    eventId: 2,
                    actionId: "event-2",
                    revision: "undo-revision",
                    outboundRecords: [outboundRecord("undo-revision", 2)],
                  },
                },
                {
                  type: "redo",
                  name: "undo",
                  result: {
                    authoredKind: "Redo",
                    status: "Disposed",
                    authoredCount: 1,
                    outboundCount: 1,
                    authoredEventIds: [3],
                    submittedRevisions: ["redo-revision"],
                    outboundRecords: [outboundRecord("redo-revision", 3)],
                  },
                },
              ],
              sequencedHistory: [
                { revision: "default-revision" },
                { revision: "undo-revision" },
                { revision: "redo-revision" },
              ],
              acceptedOperations: [
                acceptedOperation("default-revision", 1),
                acceptedOperation("undo-revision", 2),
                acceptedOperation("redo-revision", 3),
              ],
            },
          })],
        };
      }
      const item = {
        id: implementation,
        implementation,
        sourceId: source.id,
        runId: "current",
        profileDigest: loaded.profileDigest,
        documentId: `undo-kinds-${implementation}`,
        localKinds: ["Default", "Undo", "Redo"],
        factoryAvailability: [true, true, true],
        handleStatuses: ["Valid", "Disposed"],
        settlements: ["FullyApplied", "FullyApplied", "FullyApplied"],
        authoredCounts: [1, 1, 1],
        outboundCounts: [1, 1, 1],
        finalTree: structuredClone(source.expectedSnapshots.redone),
        passed: true,
        failed: false,
        skipped: false,
        error: null,
        artifacts: [],
      };
      item.artifacts = [artifact(
        "undo-redo-kind",
        implementation,
        item.documentId,
        {
          measured: reloadMeasuredPayload(item),
          raw: { sourceId: source.id, sourceArtifacts: source.artifacts },
        },
      )];
      return item;
    }),
  };
  const undoRedoReconnect = ["javascript", "erlang"].map((implementation) => {
    const item = {
      id: `undo-redo-reconnect:${implementation}`,
      implementation,
      runId: "current",
      profileDigest: loaded.profileDigest,
      documentId: `undo-reconnect-${implementation}`,
      liveHandleBeforeDisconnect: "Valid",
      liveHandleAfterReconnect: "Valid",
      postUndoHandleStatus: "Disposed",
      undoKind: "Undo",
      settlement: "FullyApplied",
      authoredCount: 1,
      outboundCount: 1,
      expectedTree: { phase: "baseline", peer: true },
      finalTree: { phase: "baseline", peer: true },
      passed: true,
      failed: false,
      skipped: false,
      error: null,
      artifacts: [],
    };
    item.artifacts = [artifact(
      "undo-redo-reconnect",
      item.id,
      item.documentId,
      {
        measured: reloadMeasuredPayload(item),
        raw: {
          checkpoint: {
            label: "settled",
            observations: [{
              implementation,
              wholeTree: structuredClone(item.finalTree),
              commits: undoCommitEvents(true).filter(({ kind }) => kind === "Undo"),
            }],
          },
          eventTrace: undoCommitEvents(true),
          retained: withTransportEvidence({
            name: "edit",
            kind: "Default",
            factoryAvailable: true,
            status: "Valid",
            eventId: 1,
            actionId: "event-1",
            revision: "default-revision",
            outboundRecords: [outboundRecord("default-revision", 1)],
          }),
          reconnectLifecycle: {
            beforeDisconnect: withTransportEvidence({
              name: "edit",
              kind: "Default",
              factoryAvailable: true,
              status: "Valid",
              eventId: 1,
              actionId: "event-1",
              revision: "default-revision",
              outboundRecords: [outboundRecord("default-revision", 1)],
            }),
            afterReconnect: { name: "edit", status: "Valid" },
            postUndo: { name: "edit", status: "Disposed" },
          },
          lifecycle: withTransportEvidence({
            name: "edit",
            status: "Disposed",
            authoredKind: "Undo",
            authoredCount: 1,
            outboundCount: 1,
            authoredEventIds: [2],
            actionId: "event-2",
            submittedRevisions: ["undo-revision"],
            outboundRecords: [outboundRecord("undo-revision", 2)],
            settlement: "FullyApplied",
          }),
          sequencedHistory: [{ revision: "undo-revision", kind: "Undo" }],
          acceptedOperations: [
            acceptedOperation("default-revision", 1),
            acceptedOperation("undo-revision", 2),
          ],
          handleNames: ["edit"],
        },
      },
    )];
    return item;
  });
  const undoRedoReloadMatrix = Object.fromEntries(implementations.map((writer) => [
    writer,
    Object.fromEntries(["undo", "redo"].map((stage, stageIndex) => [
      stage,
      Object.fromEntries(implementations.map((reader, readerIndex) => {
        const attributesBytes = Buffer.from(JSON.stringify({
          sequenceNumber: 70 + stageIndex, minimumSequenceNumber: 0,
        }));
        const blobBytes = reader === "upstream" ? attributesBytes
          : Buffer.from(JSON.stringify({
              sha: `${writer}-${stage}-attributes-blob`,
              encoding: "base64", content: attributesBytes.toString("base64"),
            }));
        const blobHash = createHash("sha256").update(blobBytes).digest("hex");
        const item = {
          writer,
          reader,
          stage,
          runId: "current",
          profileDigest: loaded.profileDigest,
          documentId: `undo-reload-${writer}-${stage}`,
          writerVersion: `${writer}-${stage}-version`,
          loadedVersion: `${writer}-${stage}-version`,
          snapshotSequenceNumber: 70 + stageIndex,
          publicationReferenceSequenceNumber: 70 + stageIndex,
          consumedSnapshotSequenceNumber: 70 + stageIndex,
          replayStartSequenceNumber: 70 + stageIndex + readerIndex,
          selectedSummaryRequests: [`${writer}-${stage}-version`],
          loadEvidence: {
            loadedVersion: `${writer}-${stage}-version`,
            snapshotSequenceNumber: 70 + stageIndex,
            ...(reader === "upstream"
              ? {
                  selectedSummaryTreeId: `${writer}-${stage}-root-tree`,
                  selectedTreeRequests: [`${writer}-${stage}-root-tree`],
                  selectedBlobRequests: [{
                    id: `${writer}-${stage}-attributes-blob`,
                    hash: blobHash,
                    snapshotSequenceNumber: 70 + stageIndex,
                  }],
                  rawLoadIdentity: {
                    loadedVersion: `${writer}-${stage}-version`,
                    snapshotSequenceNumber: 70 + stageIndex,
                    treeId: `${writer}-${stage}-root-tree`,
                    protocolTreeId: `${writer}-${stage}-protocol-tree`,
                    blobId: `${writer}-${stage}-attributes-blob`,
                    blobHash,
                  },
                }
              : {
                  rawLoadIdentity: {
                    loadedVersion: `${writer}-${stage}-version`,
                    snapshotSequenceNumber: 70 + stageIndex,
                    commitId: `${writer}-${stage}-version`,
                    rootTreeId: `${writer}-${stage}-root-tree`,
                    protocolTreeId: `${writer}-${stage}-protocol-tree`,
                    blobId: `${writer}-${stage}-attributes-blob`,
                    responseHash: blobHash,
                  },
                }),
            replayStartSequenceNumber: 70 + stageIndex + readerIndex,
            selectedSummaryRequests: [`${writer}-${stage}-version`],
          },
          loaded: true,
          historicalHandleAvailable: false,
          historicalRetainError: "No unretained local commit is available",
          historicalLoadCommits: [],
          loadedTree: { writer, reader, stage },
          expectedPublishedTree: { writer, reader, stage },
          newLocalKind: "Default",
          newFactoryAvailable: true,
          newHandleStatus: "Valid",
          postUndoHandleStatus: "Disposed",
          undoKind: "Undo",
          settlement: "FullyApplied",
          authoredCount: 1,
          outboundCount: 1,
          finalTree: { writer, reader, stage },
          passed: true,
          failed: false,
          skipped: false,
          error: null,
          artifacts: [],
        };
        item.artifacts = [artifact(
          "undo-redo-reload",
          `${writer}:${stage}->${reader}`,
          item.documentId,
          {
            measured: reloadMeasuredPayload(item),
            raw: {
              publication: {
                version: `${writer}-${stage}-version`,
                referenceSequenceNumber: 70 + stageIndex,
                snapshotSequenceNumber: 70 + stageIndex,
                sequenceNumber: 80 + stageIndex,
                checkpoint: {
                  implementation: writer,
                  wholeTree: structuredClone(item.expectedPublishedTree),
                },
              },
              load: item.loadEvidence,
              boundaryStorageResponses: reader === "upstream"
                ? [
                    {
                      operation: "getVersions",
                      versions: [{
                        id: `${writer}-${stage}-version`,
                        treeId: `${writer}-${stage}-root-tree`,
                      }],
                    },
                    {
                      operation: "getSnapshotTree",
                      id: `${writer}-${stage}-root-tree`,
                      tree: {
                        id: `${writer}-${stage}-root-tree`,
                        blobs: {},
                        trees: {
                          ".protocol": {
                            id: `${writer}-${stage}-protocol-tree`,
                            blobs: {
                              attributes:
                                `${writer}-${stage}-attributes-blob`,
                            },
                            trees: {},
                          },
                        },
                      },
                    },
                    {
                      operation: "readBlob",
                      id: `${writer}-${stage}-attributes-blob`,
                      byteLength: 1,
                      hash: "a".repeat(64),
                      snapshotSequenceNumber: 70 + stageIndex,
                    },
                    {
                      operation: "fetchMessages",
                      from: 70 + stageIndex + readerIndex,
                    },
                  ]
                : [
                    {
                      status: 200,
                      path: `/git/commits/${writer}-${stage}-version`,
                      responseHash: "1".repeat(64),
                      storageResponse: {
                        kind: "commit",
                        requestedId: `${writer}-${stage}-version`,
                        treeId: `${writer}-${stage}-root-tree`,
                      },
                    },
                    {
                      status: 200,
                      path: `/git/trees/${writer}-${stage}-root-tree`,
                      responseHash: "2".repeat(64),
                      storageResponse: {
                        kind: "tree",
                        requestedId: `${writer}-${stage}-root-tree`,
                        entries: [{
                          path: ".protocol",
                          type: "tree",
                          id: `${writer}-${stage}-protocol-tree`,
                        }],
                      },
                    },
                    {
                      status: 200,
                      path: `/git/trees/${writer}-${stage}-protocol-tree`,
                      responseHash: "3".repeat(64),
                      storageResponse: {
                        kind: "tree",
                        requestedId: `${writer}-${stage}-protocol-tree`,
                        entries: [{
                          path: "attributes",
                          type: "blob",
                          id: `${writer}-${stage}-attributes-blob`,
                        }],
                      },
                    },
                    {
                      status: 200,
                      path: `/git/blobs/${writer}-${stage}-attributes-blob`,
                      responseHash: blobHash,
                      storageResponse: {
                        kind: "blob",
                        requestedId: `${writer}-${stage}-attributes-blob`,
                        snapshotSequenceNumber: 70 + stageIndex,
                      },
                    },
                  ],
              storageResponses: {
                commit: {
                  kind: "commit",
                  requestedId: `${writer}-${stage}-version`,
                  treeId: `${writer}-${stage}-root-tree`,
                },
                trees: [
                  {
                    kind: "tree",
                    requestedId: `${writer}-${stage}-root-tree`,
                    entries: [{
                      path: ".protocol",
                      type: "tree",
                      id: `${writer}-${stage}-protocol-tree`,
                    }],
                  },
                  {
                    kind: "tree",
                    requestedId: `${writer}-${stage}-protocol-tree`,
                    entries: [{
                      path: "attributes",
                      type: "blob",
                      id: `${writer}-${stage}-attributes-blob`,
                    }],
                  },
                ],
                blob: {
                  kind: "blob",
                  requestedId: `${writer}-${stage}-attributes-blob`,
                  snapshotSequenceNumber: 70 + stageIndex,
                  responseHash: blobHash,
                },
              },
              loaded: {
                wholeTree: structuredClone(item.finalTree),
                commits: [],
                rawLoadIdentity: item.loadEvidence.rawLoadIdentity,
              },
              final: {
                wholeTree: structuredClone(item.finalTree),
                commits: undoCommitEvents(true),
              },
              retained: withTransportEvidence({
                name: "post-load",
                kind: "Default",
                factoryAvailable: true,
                status: "Valid",
                eventId: 1,
                actionId: "event-1",
                revision: "default-revision",
                outboundRecords: [outboundRecord("default-revision", 1)],
              }),
              lifecycle: withTransportEvidence({
                name: "post-load",
                status: "Disposed",
                authoredKind: "Undo",
                authoredCount: 1,
                outboundCount: 1,
                authoredEventIds: [2],
                actionId: "event-2",
                submittedRevisions: ["undo-revision"],
                outboundRecords: [outboundRecord("undo-revision", 2)],
                settlement: "FullyApplied",
              }),
              postUndoStatus: { name: "post-load", status: "Disposed" },
              sequencedHistory: [{ revision: "undo-revision", kind: "Undo" }],
              acceptedOperations: [
                acceptedOperation("default-revision", 1),
                acceptedOperation("undo-revision", 2),
              ],
              handleNames: ["post-load"],
            },
          },
        )];
        return [reader, item];
      })),
    ])),
  ]));
  const localBranches = localBranchReport();
  for (const name of requiredLocalBranchSections) {
    const section = localBranches[name];
    section.runId = "current";
    section.profileDigest = loaded.profileDigest;
    for (const row of section.implementations ?? section.cells) {
      const subject = `${name}:${row.id ?? row.implementation}`;
      row.artifacts = [artifact("local-branch", subject, null, {
        result: structuredClone(row),
      })];
    }
  }
  const report = {
    formatVersion: 1,
    runId: "current",
    profileDigest: loaded.profileDigest,
    profile: loaded.profile,
    reference,
    service: {
      ...service,
      runId: "current",
      profileDigest: loaded.profileDigest,
      preflightArtifact: artifact(
        "service-preflight",
        "service",
        null,
        { reference, service, realService: true },
      ),
    },
    realService: true,
    mode: "acceptance",
    seed: 42,
    iterations: 300,
    seededAccounting: {
      requested: 300,
      generated: 300,
      executed: 300,
      seed: 42,
      profiles: { object: 60, map: 60, schema: 60, array: 60, identifier: 60 },
    },
    deterministic,
    reconnect,
    failures,
    identifierFields,
    seeded,
    reload,
    mapReload,
    schemaCompatibility,
    schemaRaces,
    schemaReconnect,
    schemaReloadMatrix,
    schemaTailReloadMatrix,
    arrayReload,
    identifierReloadMatrix,
    transactionCallbacks,
    transactionConstraints,
    transactionReconnect,
    transactionReloadMatrix,
    undoRedoKinds,
    undoRedoConcurrent,
    undoRedoReconnect,
    undoRedoReloadMatrix,
    ...localBranches,
    corpus: Object.fromEntries(implementations.slice(1).map((target) => {
      const output = "1 passed · 0 failed · 100 ms · coverage disabled";
      return [target, {
        target,
        runId: "current",
        profileDigest: loaded.profileDigest,
        passed: true,
        skipped: false,
        executedCount: 1,
        artifacts: [artifact("corpus", target, null, {
          command: ["gleam", ...corpusCommand(target)],
          exitCode: 0,
          executedCount: 1,
          output,
        })],
      }];
    })),
    skipped: [],
    divergences: [],
  };
  const revisionPattern = new RegExp([...revisionIds.keys()]
    .sort((left, right) => right.length - left.length)
    .map((value) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
    .join("|"), "g");
  const serialize = (value) => JSON.stringify(value)
    .replace(revisionPattern, (revision) => revisionIds.get(revision));
  await Promise.all([...artifactFiles].map(([path, value]) =>
    writeFile(join(owned, path), `${serialize(value)}\n`)));
  const artifacts = await createArtifactEvidence(owned, [...artifactFiles.keys()]);
  const expected = {
    runId: "current",
    profileDigest: loaded.profileDigest,
    profile: loaded.profile,
    seed: 42,
    iterations: 300,
    mode: "acceptance",
    artifactDirectory: owned,
    artifacts,
  };
  return { artifacts, expected, loaded, owned, report: JSON.parse(serialize(report)) };
}

test("an empty result cannot prove interoperability", async () => {
  const { expected, loaded, report } = await validFixture();
  assert.throws(() => validateInteropReport({
    formatVersion: 1,
    runId: "current",
    profileDigest: loaded.profileDigest,
    profile: loaded.profile,
    reference,
    service: {
      ...service,
      runId: "current",
      profileDigest: loaded.profileDigest,
      preflightArtifact: report.service.preflightArtifact,
    },
    realService: true,
    mode: "acceptance",
    seed: 42,
    iterations: 300,
    deterministic: [],
    reconnect: [],
    failures: [],
    seeded: [],
    reload: {},
    mapReload: {},
    arrayReload: {},
    corpus: {},
    skipped: [],
    divergences: [],
  }, expected));
});

test("a complete current-run report satisfies the Task 15 coverage gate", async () => {
  const { expected, report } = await validFixture();
  assert.equal(validateInteropReport(report, expected), report);
});

test("completion rejects upstream reload claims without both reference kinds", async () => {
  const { expected, report } = await validFixture();
  const item = report.reload.upstream.javascript;
  item.summaryReferences = [];
  expected.artifacts.get(item.artifacts[0]).claim.measured.summaryReferences = [];
  assert.throws(() => validateInteropReport(report, expected), /reference/);
});

test("branch sections reject copied prior-run and prior-profile evidence", async () => {
  for (const section of requiredLocalBranchSections) {
    for (const [name, mutate] of [
      ["run", (report) => {
        report[section].runId = "prior-run";
      }],
      ["profile", (report) => {
        report[section].profileDigest = "0".repeat(64);
      }],
    ]) {
      const { expected, report } = await validFixture();
      mutate(report);
      assert.throws(
        () => validateInteropReport(report, expected),
        /another run|another profile/i,
        `${section} ${name}`,
      );
    }
  }
});

test("branch sections require verified captured artifacts", async () => {
  for (const section of requiredLocalBranchSections) {
    const { expected, report } = await validFixture();
    const rows = report[section].implementations ?? report[section].cells;
    delete rows[0].artifacts;
    assert.throws(
      () => validateInteropReport(report, expected),
      /artifact/i,
      section,
    );
  }
});

test("branch artifacts reject prior-run and prior-profile captures", async () => {
  for (const [name, mutate] of [
    ["run", (claim) => { claim.runId = "prior-run"; }],
    ["profile", (claim) => { claim.profileDigest = "0".repeat(64); }],
  ]) {
    const { expected, owned, report } = await validFixture();
    const row = report.localBranchConcurrent.cells[0];
    const reference = row.artifacts[0];
    const path = join(owned, reference);
    const claim = JSON.parse(await readFile(path, "utf8"));
    mutate(claim);
    await writeFile(path, `${JSON.stringify(claim)}\n`);
    expected.artifacts =
      await createArtifactEvidence(owned, [...expected.artifacts.keys()]);
    assert.throws(
      () => validateInteropReport(report, expected),
      /artifact belongs to another run|artifact uses another profile/i,
      name,
    );
  }
});

test("Identifier coverage rejects missing authors, refusals, and reload cells", async () => {
  const cases = [
    {
      mutate(report) {
        report.identifierFields.pairs = report.identifierFields.pairs.filter(
          ({ id }) => !id.includes("erlang"),
        );
      },
      pattern: /pair|erlang|coverage/i,
    },
    {
      mutate(report) {
        report.identifierFields.pairs = report.identifierFields.pairs.filter(
          ({ id }) => !id.includes("upstream"),
        );
      },
      pattern: /pair|upstream|coverage/i,
    },
    {
      mutate(report) {
        report.identifierFields.failures.pop();
      },
      pattern: /refusal|failure|coverage/i,
    },
    {
      mutate(report) {
        delete report.identifierReloadMatrix.upstream.erlang;
      },
      pattern: /reload|reader|cell/i,
    },
  ];
  for (const { mutate, pattern } of cases) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(() => validateInteropReport(report, expected), pattern);
  }
});

test("transaction coverage rejects missing sections, pairs, orders, and cells", async () => {
  const cases = [
    { mutate(report) { delete report.transactionCallbacks; },
      pattern: /missing transactioncallbacks/i },
    { mutate(report) { delete report.transactionConstraints; },
      pattern: /missing transactionconstraints/i },
    { mutate(report) { delete report.transactionReconnect; },
      pattern: /missing transactionreconnect/i },
    { mutate(report) { delete report.transactionReloadMatrix; },
      pattern: /missing transactionreloadmatrix/i },
    {
      mutate(report) {
        report.transactionCallbacks.pairs = report.transactionCallbacks.pairs
          .filter(({ id }) => !id.includes("erlang"));
      },
      pattern: /three client pairs|lacks/i,
    },
    {
      mutate(report) {
        delete report.transactionCallbacks.pairs[0]
          .authors[report.transactionCallbacks.pairs[0].authors.upstream
            ? "upstream"
            : Object.keys(report.transactionCallbacks.pairs[0].authors)[0]];
      },
      pattern: /lacks a real author/i,
    },
    {
      mutate(report) {
        report.transactionCallbacks.pairs[0]
          .authors[Object.keys(report.transactionCallbacks.pairs[0].authors)[0]]
          .commit.nestedScopes = 0;
      },
      pattern: /nested transaction scope/i,
    },
    {
      mutate(report) {
        report.transactionCallbacks.pairs[0]
          .authors[Object.keys(report.transactionCallbacks.pairs[0].authors)[0]]
          .abort.peerObserved = true;
      },
      pattern: /abort reached a peer/i,
    },
    {
      mutate(report) {
        report.transactionConstraints = report.transactionConstraints
          .filter(({ order }) => order !== "remove-first");
      },
      pattern: /both race orderings/i,
    },
    {
      mutate(report) {
        const cell = report.transactionConstraints
          .find(({ order }) => order === "remove-first");
        cell.transactionApplied = true;
      },
      pattern: /against its race ordering/i,
    },
    {
      mutate(report) {
        report.transactionReconnect[0].evidence.transaction
          .resubmittedCommitCount = 2;
      },
      pattern: /duplicated or lost/i,
    },
    {
      mutate(report) {
        report.transactionReconnect[0].evidence.transaction.aborted
          .outboundCount = 1;
      },
      pattern: /aborted transaction queued an operation/i,
    },
    {
      mutate(report) { delete report.transactionReloadMatrix.upstream.erlang; },
      pattern: /all three readers for upstream/i,
    },
    {
      mutate(report) {
        report.transactionReloadMatrix.javascript.erlang.postLoadAuthored
          .sequencedCommitCount = 2;
      },
      pattern: /not one sequenced commit/i,
    },
    {
      mutate(report) {
        report.transactionReloadMatrix.erlang.upstream.historyVerified = false;
      },
      pattern: /did not verify history/i,
    },
    {
      mutate(report) {
        report.transactionReloadMatrix.erlang.upstream.historyEvidence
          .composedCommitCount = 0;
      },
      pattern: /did not restore the writer's composed commit/i,
    },
    {
      mutate(report) {
        report.transactionReloadMatrix.javascript.javascript.constrainedNode
          .index = 2;
      },
      pattern: /moved to another position/i,
    },
  ];
  for (const { mutate, pattern } of cases) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(() => validateInteropReport(report, expected), pattern);
  }
});

test("undo and redo coverage rejects missing sections and observations", async () => {
  const cases = [
    ["section", (report) => { delete report.undoRedoKinds; }],
    ["implementation", (report) => {
      report.undoRedoKinds.implementations.pop();
    }],
    ["race ordering", (report) => {
      report.undoRedoConcurrent = report.undoRedoConcurrent.filter(
        ({ order }) => order !== "b-first",
      );
    }],
    ["field-kind row", (report) => {
      report.undoRedoConcurrent = report.undoRedoConcurrent.filter(
        ({ fieldKind }) => fieldKind !== "move",
      );
    }],
    ["reload cell", (report) => {
      delete report.undoRedoReloadMatrix.javascript.redo.erlang;
    }],
    ["settlement observation", (report) => {
      report.undoRedoConcurrent[0].settlements.pop();
    }],
  ];
  for (const [label, mutate] of cases) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(
      () => validateInteropReport(report, expected),
      /undo|redo|settlement|implementation|race|field|reload/i,
      label,
    );
  }
});

test("undo and redo evidence rejects concrete proof mutations", async () => {
  const cases = [
    ["constant authored count", (report) => {
      report.undoRedoConcurrent[0].authoredCounts[1] = 0;
    }],
    ["inferred reconnect status", (report) => {
      report.undoRedoReconnect[0].liveHandleAfterReconnect = "Invalid";
    }],
    ["wrong converged tree", (report) => {
      report.undoRedoConcurrent[0].snapshots.undone.peer = false;
    }],
    ["lost peer edit in final tree", (report) => {
      report.undoRedoConcurrent[0].finalTree.peer = false;
    }],
    ["missing artifact", (report) => {
      report.undoRedoConcurrent[0].artifacts = [];
    }],
    ["duplicate artifact", (report) => {
      report.undoRedoConcurrent[0].artifacts.push(
        report.undoRedoConcurrent[0].artifacts[0],
      );
    }],
    ["mislabeled artifact", (report) => {
      report.undoRedoConcurrent[0].artifacts =
        report.undoRedoReconnect[0].artifacts;
    }],
    ["wrong run", (report) => {
      report.undoRedoConcurrent[0].runId = "other";
    }],
    ["wrong document", (report) => {
      report.undoRedoConcurrent[0].documentId = "other";
    }],
    ["failed implementation", (report) => {
      report.undoRedoConcurrent[0].failed = true;
    }],
    ["error-shaped implementation", (report) => {
      report.undoRedoConcurrent[0].error = { message: "failed" };
    }],
    ["fake writer version", (report) => {
      report.undoRedoReloadMatrix.javascript.undo.erlang.loadedVersion = "fake";
    }],
    ["fake load evidence", (report) => {
      report.undoRedoReloadMatrix.javascript.undo.erlang
        .loadEvidence.selectedSummaryRequests = ["fake"];
    }],
    ["wrong snapshot sequence", (report) => {
      report.undoRedoReloadMatrix.javascript.undo.erlang
        .replayStartSequenceNumber = 0;
    }],
    ["unrelated historical error", (report) => {
      report.undoRedoReloadMatrix.javascript.undo.erlang
        .historicalRetainError = "Transport timeout";
    }],
    ["historical local factory", (report) => {
      report.undoRedoReloadMatrix.javascript.undo.erlang
        .historicalLoadCommits.push({
          type: "commit",
          local: true,
          factoryAvailable: true,
        });
    }],
    ["missing lifecycle record", (report) => {
      report.seeded[0].undoRedo.pop();
    }],
    ["duplicate lifecycle record", (report) => {
      report.seeded[0].undoRedo.push(structuredClone(report.seeded[0].undoRedo[0]));
    }],
    ["reordered lifecycle record", (report) => {
      report.seeded[0].undoRedo.reverse();
    }],
    ["error-shaped lifecycle result", (report) => {
      report.seeded[0].undoRedo[0].result = { error: "failed" };
    }],
  ];
  for (const [label, mutate] of cases) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(
      () => validateInteropReport(report, expected),
      undefined,
      label,
    );
  }
});

test("undo and redo rows are derived from raw artifacts", async () => {
  for (const [label, select, mutate] of [
    ["concurrent phase tree", (report) => report.undoRedoConcurrent[0],
      (item, measured) => {
        item.snapshots.undone.peer = false;
        measured.snapshots.undone.peer = false;
      }],
    ["reconnect tree", (report) => report.undoRedoReconnect[0],
      (item, measured) => {
        item.finalTree.peer = false;
        measured.finalTree.peer = false;
      }],
    ["reload final tree",
      (report) => report.undoRedoReloadMatrix.javascript.undo.erlang,
      (item, measured) => {
        item.finalTree.changed = true;
        measured.finalTree.changed = true;
      }],
  ]) {
    const { expected, report } = await validFixture();
    const item = select(report);
    const claim = expected.artifacts.get(item.artifacts[0]).claim;
    mutate(item, claim.measured);
    assert.throws(
      () => validateInteropReport(report, expected),
      undefined,
      label,
    );
  }

  const { expected, report } = await validFixture();
  const item = report.undoRedoConcurrent[0];
  expected.artifacts.get(item.artifacts[0]).claim.raw
    .checkpoints.undone.wholeTree.peer = false;
  assert.throws(() => validateInteropReport(report, expected));
});

test("revert actions require one original native send and one accepted operation", async () => {
  for (const [label, mutate] of [
    ["duplicate original send", (raw) => {
      const result = raw.lifecycle.find(({ type }) => type === "undo").result;
      result.outboundRecords.push(structuredClone(result.outboundRecords[0]));
      result.outboundRecords[1].sendId += 1;
    }],
    ["retry mislabeled as original", (raw) => {
      const result = raw.lifecycle.find(({ type }) => type === "undo").result;
      result.outboundRecords.push({
        ...structuredClone(result.outboundRecords[0]),
        sendId: result.outboundRecords[0].sendId + 1,
        classification: "original",
      });
    }],
    ["duplicate accepted operation", (raw) => {
      raw.acceptedOperations.push(structuredClone(raw.acceptedOperations[1]));
      raw.acceptedOperations.at(-1).outerSequenceNumber += 1;
    }],
    ["accepted operation changed", (raw) => {
      raw.acceptedOperations[1].commits[0].revision = "other-revision";
    }],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.undoRedoConcurrent[0];
    mutate(expected.artifacts.get(item.artifacts[0]).claim.raw);
    assert.throws(() => validateInteropReport(report, expected), undefined, label);
  }
});

test("undo and redo kind rows recursively validate complete source artifacts", async () => {
  for (const [label, mutate] of [
    ["missing source", (_source, kindRaw) => {
      kindRaw.sourceArtifacts = ["evidence/missing-source.json"];
    }],
    ["missing checkpoint", (source) => {
      delete source.checkpoints.undone;
    }],
    ["changed phase tree", (source) => {
      source.checkpoints.redone.wholeTree = { title: "wrong" };
    }],
    ["missing lifecycle", (source) => {
      source.lifecycle = [];
    }],
    ["missing accepted operation", (source) => {
      source.acceptedOperations = source.acceptedOperations.slice(0, 1);
    }],
    ["changed factory", (source) => {
      Object.values(source.eventTrace).flat().find(
        ({ type, local }) => type === "commit" && local === true,
      ).factoryAvailable = false;
    }],
    ["changed handle transition", (source) => {
      source.lifecycle.find(({ type }) => type === "undo").result.status = "Valid";
    }],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.undoRedoKinds.implementations[0];
    const kindRaw = expected.artifacts.get(item.artifacts[0]).claim.raw;
    const source = expected.artifacts.get(kindRaw.sourceArtifacts[0]).claim.raw;
    mutate(source, kindRaw);
    assert.throws(() => validateInteropReport(report, expected), undefined, label);
  }
});

test("reload cells use independent raw publication and reader load identities", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReloadMatrix.javascript.undo.erlang;
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  item.snapshotSequenceNumber -= 1;
  item.publicationReferenceSequenceNumber -= 1;
  item.consumedSnapshotSequenceNumber -= 1;
  claim.measured.snapshotSequenceNumber = item.snapshotSequenceNumber;
  claim.measured.publicationReferenceSequenceNumber =
    item.publicationReferenceSequenceNumber;
  claim.measured.consumedSnapshotSequenceNumber =
    item.consumedSnapshotSequenceNumber;
  claim.raw.publication.referenceSequenceNumber = item.snapshotSequenceNumber;
  claim.raw.loaded.snapshotSequenceNumber = item.snapshotSequenceNumber;
  assert.throws(() => validateInteropReport(report, expected));
});

test("seeded undo lifecycle requires exact Default event and accepted revisions", async () => {
  for (const [label, mutate] of [
    ["missing default event", (raw) => {
      const observation = raw.checkpoints.at(-1).observations.find(
        ({ commits }) => commits?.some(({ kind }) => kind === "Default"),
      );
      observation.commits = observation.commits.filter(
        ({ type, kind }) => type !== "commit" || kind !== "Default",
      );
    }],
    ["default revision substituted", (raw) => {
      const observation = raw.checkpoints.at(-1).observations.find(
        ({ commits }) => commits?.some(({ kind }) => kind === "Default"),
      );
      observation.commits.find(
        ({ type, kind }) => type === "commit" && kind === "Default",
      ).revision = "substituted-default";
    }],
    ["default accepted operation removed", (raw) => {
      raw.acceptedOperations = raw.acceptedOperations.filter(
        ({ clientSequenceNumber }) => clientSequenceNumber !== 1,
      );
      raw.acceptedOperationPayloads = raw.acceptedOperationPayloads.filter(
        ({ clientSequenceNumber }) => clientSequenceNumber !== 1,
      );
    }],
    ["undo accepted operation removed", (raw) => {
      raw.acceptedOperations = raw.acceptedOperations.filter(
        ({ clientSequenceNumber }) => clientSequenceNumber !== 2,
      );
      raw.acceptedOperationPayloads = raw.acceptedOperationPayloads.filter(
        ({ clientSequenceNumber }) => clientSequenceNumber !== 2,
      );
    }],
    ["failed settlement", (raw) => {
      const observation = raw.checkpoints.at(-1).observations.find(
        ({ commits }) => commits?.some(({ type }) => type === "settlement"),
      );
      observation.commits.find(({ type }) => type === "settlement").outcome =
        "FullyDropped";
    }],
    ["success with error", (raw) => {
      raw.lifecycle.find(({ type }) => type === "undo").result.error =
        "revert failed";
    }],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.seeded.find(({ undoRedo }) => undoRedo.length > 0);
    mutate(expected.artifacts.get(item.artifacts[0]).claim.raw);
    assert.throws(
      () => validateInteropReport(report, expected),
      undefined,
      label,
    );
  }
});

test("same-transport duplicate sends cannot be forged as reconnect retries", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReconnect[0];
  const raw = expected.artifacts.get(item.artifacts[0]).claim.raw;
  const original = raw.lifecycle.outboundRecords[0];
  raw.lifecycle.outboundRecords.push({
    ...structuredClone(original),
    sendId: original.sendId + 1,
    classification: "reconnect-retry",
  });
  assert.throws(() => validateInteropReport(report, expected));
});

test("BEAM revision joins require raw accepted operations and exact identities", async () => {
  for (const [label, mutate] of [
    ["made-up stable revision", (raw) => {
      raw.lifecycle.submittedRevisions = ["made-up-revision"];
      raw.eventTrace.find(
        ({ type, kind }) => type === "commit" && kind === "Undo",
      ).revision = "made-up-revision";
      raw.sequencedHistory = [{ revision: "made-up-revision", kind: "Undo" }];
    }],
    ["removed raw accepted payloads", (raw) => {
      delete raw.acceptedOperationPayloads;
    }],
    ["removed raw sequenced history", (raw) => {
      delete raw.sequencedHistory;
    }],
    ["null revision wildcard", (raw) => {
      const authored = raw.eventTrace.find(
        ({ type, kind }) => type === "commit" && kind === "Undo",
      );
      authored.revision = null;
      authored.actionId = "forged-action";
    }],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.undoRedoReconnect.find(
      ({ implementation }) => implementation === "erlang",
    );
    mutate(expected.artifacts.get(item.artifacts[0]).claim.raw);
    assert.throws(
      () => validateInteropReport(report, expected),
      undefined,
      label,
    );
  }
});

test("reconnect and reload rows bind every lifecycle claim to raw evidence", async () => {
  for (const [label, select, mutate] of [
    ["wrong loaded wholeTree",
      (report) => report.undoRedoReloadMatrix.javascript.undo.erlang,
      (raw) => {
        raw.loaded.wholeTree = { wrong: true };
      }],
    ["false reconnect retained factory",
      (report) => report.undoRedoReconnect[0],
      (raw) => {
        raw.retained.factoryAvailable = false;
        raw.reconnectLifecycle.beforeDisconnect.factoryAvailable = false;
      }],
    ["removed reload local-event factory",
      (report) => report.undoRedoReloadMatrix.javascript.undo.erlang,
      (raw) => {
        delete raw.final.commits.find(
          ({ type, kind }) => type === "commit" && kind === "Default",
        ).factoryAvailable;
      }],
    ["valid post-undo status",
      (report) => report.undoRedoReconnect[0],
      (raw) => {
        raw.reconnectLifecycle.postUndo.status = "Valid";
      }],
  ]) {
    const { expected, report } = await validFixture();
    const item = select(report);
    mutate(expected.artifacts.get(item.artifacts[0]).claim.raw);
    assert.throws(
      () => validateInteropReport(report, expected),
      undefined,
      label,
    );
  }
});

test("reload identity follows the selected raw commit tree and blob responses", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReloadMatrix.javascript.undo.erlang;
  const raw = expected.artifacts.get(item.artifacts[0]).claim.raw;
  raw.storageResponses.blob.snapshotSequenceNumber += 1;
  raw.storageResponses.blob.responseHash = "b".repeat(64);
  assert.throws(() => validateInteropReport(report, expected));
});

test("settle merges an earlier Undo collection into a later failure", async () => {
  let upstreamCalls = 0;
  const undo = {
    implementation: "upstream",
    sequenceNumber: 4,
    pendingTreeCount: 1,
    inflightSubmissionCount: 0,
    wholeTree: { title: "undo survived" },
    events: [],
    commits: [{ type: "commit", kind: "Undo", local: true }],
  };
  const partial = {
    implementation: "upstream",
    sequenceNumber: 5,
    pendingTreeCount: 1,
    inflightSubmissionCount: 0,
    wholeTree: { title: "later partial" },
    events: [],
    commits: [],
  };
  const primary = Object.assign(new Error("second collection failed"), {
    checkpoint: partial,
  });
  const stable = (implementation) => ({
    checkpoint: async () => ({
      ...undo,
      implementation,
      pendingTreeCount: 0,
      commits: [],
    }),
    awaitSynced: async () => {},
  });
  await assert.rejects(
    scenarios.settle({
      upstream: {
        checkpoint: async () => {
          upstreamCalls += 1;
          if (upstreamCalls === 1) return undo;
          throw primary;
        },
        awaitSynced: async () => {},
      },
      javascript: stable("javascript"),
      erlang: stable("erlang"),
    }),
    (error) => {
      assert.equal(error, primary);
      assert.deepEqual(error.checkpoint.observations[0], undo);
      assert(error.checkpoint.observations.some(
        ({ wholeTree }) => wholeTree.title === "later partial",
      ));
      return true;
    },
  );
});

test("round 5 derives retries from raw transport connection occurrences", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReconnect[0];
  const raw = expected.artifacts.get(item.artifacts[0]).claim.raw;
  const original = raw.lifecycle.outboundRecords[0];
  raw.lifecycle.outboundRecords.push({
    ...structuredClone(original),
    sendId: original.sendId + 1,
    classification: "reconnect-retry",
    clientId: "forged-reconnect-client",
    transportId: "forged-reconnect-client",
    connectionEpoch: original.connectionEpoch + 1,
    payload: {
      ...structuredClone(original.payload),
      clientId: "forged-reconnect-client",
    },
  });
  assert.throws(() => validateInteropReport(report, expected));
});

test("completion rejects duplicate sends on a retry connection", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReconnect[0];
  const result = expected.artifacts.get(item.artifacts[0]).claim.raw.lifecycle;
  const original = result.outboundRecords[0];
  result.transportConnections.push({
    connectionId: "connection-2", epoch: 2, state: "opened",
  });
  for (let index = 1; index <= 2; index += 1) {
    const retry = {
      ...structuredClone(original),
      sendId: original.sendId + index,
      classification: "reconnect-retry",
      transportId: "connection-2",
      connectionEpoch: 2,
      clientId: "retry-client",
    };
    retry.payload.clientId = retry.clientId;
    result.outboundRecords.push(retry);
    result.transportObservations.push({
      occurrenceId: index + 1,
      connectionId: "connection-2",
      submissions: [structuredClone(retry.payload)],
    });
    if (index === 1) {
      assert.doesNotThrow(() => validateInteropReport(report, expected));
    }
  }
  assert.throws(() => validateInteropReport(report, expected),
    /classification|same transport|connection epoch/);
});

test("completion preserves unmatched raw duplicate transport occurrences", async () => {
  const { expected, report } = await validFixture();
  const result = expected.artifacts.get(report.undoRedoReconnect[0].artifacts[0])
    .claim.raw.lifecycle;
  const occurrence = result.transportObservations[0];
  const gate = {
    connections: result.transportConnections,
    outboundOccurrences: [1, 2].map((id) => ({ ...structuredClone(occurrence), id })),
  };
  const bound = scenarios.bindOutboundTransport(result.outboundRecords, gate);
  assert.equal(bound.transportObservations.length, 2,
    "An unreported duplicate disappeared from the raw transport evidence");
  Object.assign(result, bound);
  assert.throws(() => validateInteropReport(report, expected), /transport occurrences/);
});

test("review follow-up upstream records cannot manufacture a retry connection", async () => {
  const { expected, report } = await validFixture();
  const result = expected.artifacts.get(report.undoRedoReconnect[0].artifacts[0])
    .claim.raw.lifecycle;
  const original = result.outboundRecords[0];
  const records = [original, { ...structuredClone(original), sendId: original.sendId + 1 }];
  const rawTransport = {
    connections: structuredClone(result.transportConnections),
    outboundOccurrences: [1, 2].map((id) => ({
      ...structuredClone(result.transportObservations[0]), id,
    })),
  };
  const observed = structuredClone(rawTransport);
  const transport = scenarios.outboundTransportEvidence(records, rawTransport);
  Object.assign(result, { outboundRecords: records,
    transportConnections: transport.connections, transportObservations: transport.observations });
  assert.throws(() => validateInteropReport(report, expected), /same transport|classification/);
  records[1].clientId = "forged-client";
  records[1].payload.clientId = "forged-client";
  records[1].classification = "reconnect-retry";
  assert.throws(() => {
    const forged = scenarios.outboundTransportEvidence(records, rawTransport);
    Object.assign(result, { outboundRecords: records,
      transportConnections: forged.connections, transportObservations: forged.observations });
    validateInteropReport(report, expected);
  }, /transport occurrence|same transport|classification/);
  assert.deepEqual(rawTransport, observed);
});

test("completion reconstructs the exact accepted compressor revision", async () => {
  const fixture = await validFixture();
  const item = fixture.report.undoRedoReconnect.find(
    ({ implementation }) => implementation === "erlang",
  );
  const artifact = fixture.expected.artifacts.get(item.artifacts[0]);
  const session = "294e5b4e-26d5-4187-9c51-d469f4446728";
  const stable = "294e5b4e-26d5-4187-9c51-d469f4446729";
  const original = structuredClone(artifact.claim.raw);
  for (const wire of [-2, 514]) {
    const raw = JSON.parse(JSON.stringify(original)
      .replaceAll(original.lifecycle.submittedRevisions[0], stable));
    raw.initialCompressorState = createIdCompressor().serialize(false);
    const record = raw.lifecycle.outboundRecords[0];
    const commit = record.payload.messageBatches[0][0]
      .contents.contents.contents.content.contents;
    commit.originatorId = session;
    commit.revision = wire;
    record.operationId = `revision:${session}:${wire}`;
    raw.lifecycle.transportObservations[0].submissions = [
      structuredClone(record.payload),
    ];
    const accepted = raw.acceptedOperationPayloads[1].contents.contents;
    accepted[0].contents.contents = {
      sessionId: session,
      ids: { firstGenCount: 1, count: 3, requestedClusterSize: 512,
        localIdRanges: [[1, 3]] },
    };
    accepted[1].contents.contents.contents.content.contents = structuredClone(commit);
    raw.acceptedOperations = scenarios.acceptedTreeOperations(raw.acceptedOperationPayloads);
    Object.assign(artifact.claim.raw, raw);
    assert.doesNotThrow(() => validateInteropReport(fixture.report, fixture.expected));
    // A different, allocated UUID is not the revision carried by this wire ID.
    Object.assign(artifact.claim.raw,
      JSON.parse(JSON.stringify(raw).replaceAll(stable, session)));
    assert.throws(() => validateInteropReport(fixture.report, fixture.expected),
      /revision|compressor/);
    Object.assign(artifact.claim.raw, raw);
  }
});

test("completion joins reconnect and reload lifecycle fields", async (t) => {
  const { expected, report } = await validFixture();
  assert.doesNotThrow(() => validateInteropReport(report, expected));
  for (const item of [
    report.undoRedoReconnect[0],
    report.undoRedoReloadMatrix.javascript.undo.erlang,
  ]) {
    const raw = expected.artifacts.get(item.artifacts[0]).claim.raw;
    const original = structuredClone(raw);
    for (const [label, mutate] of [
      ["authored kind", (value) => { value.lifecycle.authoredKind = "Redo"; }],
      ["revert status", (value) => { value.lifecycle.status = "Valid"; }],
      ["settlement", (value) => { value.lifecycle.settlement = "Pending"; }],
      ["revert handle", (value) => { value.lifecycle.name = "other-handle"; }],
      ["retained kind", (value) => { value.retained.kind = "Redo"; }],
      ["retained status", (value) => { value.retained.status = "Disposed"; }],
      ["status handle", (value) => {
        (value.postUndoStatus ?? value.reconnectLifecycle.postUndo).name = "other";
      }],
      ["status error", (value) => {
        (value.postUndoStatus ?? value.reconnectLifecycle.postUndo).error = "failed";
      }],
      ["undo factory", (value) => {
        const events = value.eventTrace ?? value.final.commits;
        events.find(({ type, kind }) => type === "commit" && kind === "Undo")
          .handleAcquired = false;
      }],
      ["contradictory settlement", (value) => {
        const events = value.eventTrace ?? value.final.commits;
        events.push({ ...events.find(
          ({ type, kind }) => type === "settlement" && kind === "Undo",
        ), outcome: "FullyDropped" });
      }],
    ]) {
      await t.test(`${item.implementation ?? item.reader}: ${label}`, () => {
        Object.assign(raw, structuredClone(original));
        mutate(raw);
        assert.throws(() => validateInteropReport(report, expected));
      });
    }
    Object.assign(raw, original);
  }
});

test("completion joins reconnect events to the final checkpoint", async () => {
  const { expected, report } = await validFixture();
  const raw = expected.artifacts.get(report.undoRedoReconnect[0].artifacts[0]).claim.raw;
  const observation = raw.checkpoint.observations[0];
  observation.commits = structuredClone(raw.eventTrace.filter(({ kind }) => kind === "Undo"));
  assert.doesNotThrow(() => validateInteropReport(report, expected));
  observation.commits[0].revision = "contradictory-checkpoint-revision";
  assert.throws(() => validateInteropReport(report, expected), /checkpoint|revision/);
});

test("round 5 resolves submitted revisions from decoded accepted allocations", async () => {
  const reconnect = async () => {
    const fixture = await validFixture();
    const item = fixture.report.undoRedoReconnect.find(
      ({ implementation }) => implementation === "erlang",
    );
    return {
      ...fixture,
      raw: fixture.expected.artifacts.get(item.artifacts[0]).claim.raw,
    };
  };
  {
    const { expected, report, raw } = await reconnect();
    raw.eventTrace.find(({ actionId, type }) =>
      actionId === raw.lifecycle.actionId && type === "commit").revision = null;
    assert.throws(() => validateInteropReport(report, expected), /checkpoint/);
  }
  {
    const { expected, report, raw } = await reconnect();
    const madeUp = "made-up-stable-revision";
    raw.lifecycle.submittedRevisions = [madeUp];
    raw.lifecycle.outboundRecords[0].stableRevision = madeUp;
    raw.lifecycle.revisionResolution.stableRevision = madeUp;
    for (const event of raw.eventTrace) {
      if (event.actionId === raw.lifecycle.actionId) event.revision = madeUp;
    }
    raw.sequencedHistory = [{ revision: madeUp, kind: "Undo" }];
    assert.throws(() => validateInteropReport(report, expected));
  }
  for (const mutate of [
    (raw) => { delete raw.lifecycle.revisionResolution; },
    (raw) => { raw.lifecycle.revisionResolution.actionId = "another-action"; },
    (raw) => { raw.lifecycle.revisionResolution.localRevision = 999; },
  ]) {
    const { expected, report, raw } = await reconnect();
    mutate(raw);
    assert.throws(() => validateInteropReport(report, expected));
  }
});

test("round 5 reload lifecycle follows the writer publication checkpoint", async () => {
  const { expected, report } = await validFixture();
  const item = report.undoRedoReloadMatrix.javascript.undo.erlang;
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  const wrong = { coordinated: "copied-only-tree" };
  item.loadedTree = structuredClone(wrong);
  item.expectedPublishedTree = structuredClone(wrong);
  item.finalTree = structuredClone(wrong);
  claim.measured.loadedTree = structuredClone(wrong);
  claim.measured.expectedPublishedTree = structuredClone(wrong);
  claim.measured.finalTree = structuredClone(wrong);
  claim.raw.loaded.wholeTree = structuredClone(wrong);
  claim.raw.final.wholeTree = structuredClone(wrong);
  assert.throws(() => validateInteropReport(report, expected));
});

test("round 5 reload identity follows raw boundary storage responses", async () => {
  {
    const { expected, report } = await validFixture();
    const item = report.undoRedoReloadMatrix.javascript.undo.erlang;
    const claim = expected.artifacts.get(item.artifacts[0]).claim;
    const load = item.loadEvidence;
    load.rawLoadIdentity.rootTreeId = "copied-root";
    load.rawLoadIdentity.protocolTreeId = "copied-protocol";
    load.rawLoadIdentity.blobId = "copied-blob";
    load.rawLoadIdentity.responseHash = "b".repeat(64);
    claim.measured.loadEvidence = structuredClone(load);
    claim.raw.load = structuredClone(load);
    claim.raw.loaded.rawLoadIdentity = structuredClone(load.rawLoadIdentity);
    claim.raw.storageResponses.commit.treeId = "copied-root";
    claim.raw.storageResponses.trees[0].requestedId = "copied-root";
    claim.raw.storageResponses.trees[0].entries[0].id = "copied-protocol";
    claim.raw.storageResponses.trees[1].requestedId = "copied-protocol";
    claim.raw.storageResponses.trees[1].entries[0].id = "copied-blob";
    claim.raw.storageResponses.blob.requestedId = "copied-blob";
    claim.raw.storageResponses.blob.responseHash = "b".repeat(64);
    assert.throws(() => validateInteropReport(report, expected));
  }
  {
    const { expected, report } = await validFixture();
    const item = report.undoRedoReloadMatrix.javascript.undo.erlang;
    const raw = expected.artifacts.get(item.artifacts[0]).claim.raw;
    const blob = raw.boundaryStorageResponses.find(
      ({ storageResponse }) => storageResponse?.kind === "blob",
    );
    blob.storageResponse.snapshotSequenceNumber += 1;
    blob.responseHash = "c".repeat(64);
    assert.throws(() => validateInteropReport(report, expected));
  }
});

test("round 5 failure paths preserve primary checkpoints before separate drains", async () => {
  const primary = {
    label: "primary",
    stage: "failed",
    observations: [{ commits: [{ type: "commit", kind: "Undo" }] }],
  };
  const drain = {
    label: "drain",
    stage: "intermediate",
    observations: [{ commits: [] }],
  };
  for (const path of [
    "deterministic",
    "reconnect",
    "reload-reader",
    "reload-writer",
    "seeded",
  ]) {
    const error = Object.assign(new Error(`${path} failed`), {
      checkpoint: structuredClone(primary),
    });
    const state = scenarios.preserveFailureCheckpoints(
      error,
      structuredClone(drain),
    );
    assert.deepEqual(error.checkpoint, primary);
    assert.deepEqual(error.primaryCheckpoint, primary);
    assert.deepEqual(error.drainCheckpoint, drain);
    assert.deepEqual(state, {
      primaryCheckpoint: primary,
      drainCheckpoint: drain,
    });
  }
  const scenarioSource = await readFile(
    join(oracleDirectory, "interop-scenarios.mjs"),
    "utf8",
  );
  const reloadSource = await readFile(
    join(oracleDirectory, "summary-interop.mjs"),
    "utf8",
  );
  assert.equal(
    scenarioSource.match(
      /preserveFailureCheckpoints\(error, drained\.checkpoint\);/g,
    )?.length,
    3,
  );
  assert.equal(
    reloadSource.match(
      /preserveFailureCheckpoints\(error, drained\.checkpoint\);/g,
    )?.length,
    2,
  );
  assert.doesNotMatch(
    `${scenarioSource}\n${reloadSource}`,
    /error\.checkpoint = drained\.checkpoint/,
  );
});

test("completion preserves every partial observation when reconnect synchronization fails", async () => {
  const observation = (implementation, kind) => ({
    implementation, sequenceNumber: 4, wholeTree: { title: "same" },
    pendingTreeCount: 0, inflightSubmissionCount: 0, events: [],
    commits: [{ type: "commit", kind, local: true }],
  });
  const primary = Object.assign(new Error("javascript reconnect failed"), {
    checkpoint: observation("javascript", "Undo"),
  });
  const secondary = Object.assign(new Error("erlang reconnect failed"), {
    checkpoint: observation("erlang", "Redo"),
  });
  const adapters = Object.fromEntries(implementations.map((implementation) => [
    implementation, {
      checkpoint: async () => observation(implementation, "Default"),
      awaitSynced: async () => {
        if (implementation === "javascript") throw primary;
        if (implementation === "erlang") {
          await new Promise((resolve) => setImmediate(resolve));
          throw secondary;
        }
      },
    },
  ]));
  await assert.rejects(scenarios.settle(adapters), (error) => {
    assert.equal(error, primary);
    assert.deepEqual(error.checkpoint.observations.map(({ commits }) => commits[0].kind),
      ["Default", "Default", "Default", "Undo", "Redo"]);
    const checkpoint = structuredClone(error.checkpoint);
    scenarios.preserveFailureCheckpoints(error, {
      observations: [observation("javascript", "drain")],
    });
    assert.deepEqual(error.primaryCheckpoint, checkpoint);
    assert.deepEqual(error.checkpoint, checkpoint);
    assert.equal(error.drainCheckpoint.observations.length, 1);
    return true;
  });
});

test("completion reconnect failure retains earlier phases before the cleanup drain", async () => {
  const owned = await temporaryDirectory("watershed-reconnect-failure-");
  let phase = "baseline";
  const primary = new Error("undo checkpoint failed");
  const observation = (implementation, kind) => ({
    implementation, sequenceNumber: 4, wholeTree: { title: phase },
    pendingTreeCount: 0, inflightSubmissionCount: 0, events: [],
    commits: [{ type: "commit", kind, local: true }],
  });
  const adapters = Object.fromEntries(implementations.map((implementation) => [
    implementation, {
      awaitSynced: async () => {},
      checkpoint: async () => {
        if (phase === "undo" && implementation === "javascript") {
          primary.checkpoint = observation(implementation, "Undo");
          phase = "drain";
          throw primary;
        }
        return observation(implementation, phase === "edited" ? "Default" : phase);
      },
    },
  ]));
  Object.assign(adapters.javascript, {
    set: async () => { phase = "edited"; },
    retainLastLocalCommit: async () => ({ name: "edit", status: "Valid" }),
    disconnect: async () => {},
    reconnect: async () => {},
    revertibleStatus: async () => ({ name: "edit", status: "Valid" }),
    revert: async () => { phase = "undo"; return {}; },
  });
  await assert.rejects(scenarios.runUndoRedoReconnectTarget({}, {
    runId: "failure-test", profileDigest: "a".repeat(64), artifactDirectory: owned,
  }, "javascript", {
    openEnvironment: async () => ({
      containers: [], natives: [], documentId: "failure-document", adapters,
    }),
  }), (error) => {
    assert.equal(error, primary);
    assert(error.primaryCheckpoint.observations.some(
      ({ commits }) => commits.some(({ kind }) => kind === "Default")),
    "The primary checkpoint lost the successful edited phase");
    assert(error.primaryCheckpoint.observations.some(
      ({ commits }) => commits.some(({ kind }) => kind === "Undo")),
    "The primary checkpoint lost the partial Undo");
    assert.equal(error.checkpoint, error.primaryCheckpoint);
    assert(error.drainCheckpoint.observations.every(
      ({ wholeTree }) => wholeTree.title === "drain"));
    return true;
  });
});

test("settle preserves surviving Undo observations when one client fails", async () => {
  const checkpoint = {
    implementation: "javascript",
    sequenceNumber: 4,
    pendingTreeCount: 0,
    inflightSubmissionCount: 0,
    wholeTree: { title: "undo survived" },
    events: [],
    commits: [{ type: "commit", kind: "Undo", local: true }],
  };
  const partialCheckpoint = {
    implementation: "erlang",
    sequenceNumber: 3,
    pendingTreeCount: 1,
    inflightSubmissionCount: 1,
    wholeTree: { title: "partial undo" },
    events: [],
    commits: [{ type: "commit", kind: "Undo", local: true }],
  };
  const primary = Object.assign(new Error("erlang failed"), {
    checkpoint: partialCheckpoint,
  });
  await assert.rejects(
    scenarios.settle({
      upstream: {
        checkpoint: async () => ({
          ...checkpoint,
          implementation: "upstream",
          commits: [],
        }),
        awaitSynced: async () => {},
      },
      javascript: {
        checkpoint: async () => checkpoint,
        awaitSynced: async () => {},
      },
      erlang: {
        checkpoint: async () => { throw primary; },
        awaitSynced: async () => {},
      },
    }),
    (error) => {
      assert.equal(error, primary);
      assert.deepEqual(error.checkpoint.observations, [
        { ...checkpoint, implementation: "upstream", commits: [] },
        checkpoint,
        partialCheckpoint,
      ]);
      assert.equal(error.clientErrors.length, 1);
      assert.equal(error.clientErrors[0].implementation, "erlang");
      assert.equal(error.clientErrors[0].error, primary);
      return true;
    },
  );
});

test("seed 42 integrates legal undo lifetimes across generated schedules", () => {
  const schedules = generateSchedules({ seed: 42, iterations: 300 });
  const intervening = new Set();
  for (const schedule of schedules) {
    const retain = schedule.actions.findIndex(
      ({ type, lifecycle }) => type === "retain" && lifecycle === "edit",
    );
    const undo = schedule.actions.findIndex(
      ({ type, lifecycle }) => type === "revert" && lifecycle === "undo",
    );
    const redo = schedule.actions.findIndex(
      ({ type, lifecycle }) => type === "revert" && lifecycle === "redo",
    );
    const dispose = schedule.actions.findIndex(({ type }) => type === "dispose");
    assert(retain >= 0 && undo > retain && redo > undo && dispose > redo);
    for (const action of schedule.actions.slice(retain + 1, undo)) {
      intervening.add(action.type);
    }
  }
  for (const type of [
    "set",
    "map-set",
    "array-insert",
    "release",
    "checkpoint",
    "transaction",
    "disconnect",
    "reconnect",
    "summarize",
    "reload",
  ]) {
    assert(intervening.has(type), `missing intervening ${type}`);
  }
});

test("seeded failure artifacts retain primary and incremental undo evidence", async () => {
  const directory = await temporaryDirectory("watershed-seeded-failure-");
  const schedule = generateSchedules({ seed: 42, iterations: 1 })[0];
  const error = new Error("primary failure");
  const state = {
    documentId: "document",
    checkpoints: [{
      label: "failure-drain",
      observations: [{
        commits: [
          { type: "commit", kind: "Undo" },
          { type: "settlement", outcome: "FullyApplied" },
        ],
      }],
    }],
    summaries: [],
    schemaTransitions: [],
    transactions: [],
    undoRedo: [{
      type: "retain",
      name: "edit-0",
      result: { kind: "Default", status: "Valid" },
    }],
    currentAction: { index: 3, type: "revert", name: "edit-0" },
  };
  const path = await writeSeededFailure({
    runId: "run",
    profileDigest: "a".repeat(64),
    artifactDirectory: directory,
  }, schedule, state, error);
  const artifact = JSON.parse(await readFile(path, "utf8"));
  assert.equal(artifact.error.message, "primary failure");
  assert.equal(artifact.seed, 42);
  assert.equal(artifact.index, 0);
  assert.deepEqual(artifact.handleNames, ["edit-0"]);
  assert.deepEqual(artifact.commitKinds, ["Undo"]);
  assert.deepEqual(artifact.settlements, ["FullyApplied"]);
  assert.equal(artifact.eventTrace.length, 1);
});

test("sequence refusals require distinct diagnostics and a stopped document", async () => {
  const { expected, report } = await validFixture();
  const diagnostics = new Map([
    ["malformed-sequence-payload",
      "message.changeset[0].data.changes[0].change expected an array"],
    ["malformed-range-count",
      "message.changeset[0].data.changes[0].change[0].count expected a positive integer"],
    ["missing-range-endpoint",
      "message.changeset[0].data.changes[0].change[0].effect.moveIn.finalEndpoint atom"],
    ["bad-child-ownership", "cross-field ownership owned ranges overlap"],
    ["invalid-sequence-content",
      "message.changeset[0].data.changes[0].change[0].changes unknown property content"],
  ]);
  const cases = report.failures.filter(({ target, caseId }) =>
    target === "javascript" && diagnostics.has(caseId));
  assert.equal(cases.length, diagnostics.size);
  for (const item of cases) {
    item.typedError.message = diagnostics.get(item.caseId);
    assert.equal(item.clientState, "stopped-after-ready", item.caseId);
    assert.equal(item.writableTreeExposedAfterRefusal, false, item.caseId);
  }
  assert.equal(validateInteropReport(report, expected), report);

  for (const item of cases) {
    const diagnostic = item.typedError.message;
    item.typedError.message =
      "message.changeset[0] change must contain exactly one data or schema member";
    assert.throws(
      () => validateInteropReport(report, expected),
      /Failure diagnostic lacks source reason or location/,
      item.caseId,
    );
    item.typedError.message = diagnostic;
  }
});

test("deterministic service order ignores submissions before each authored prefix", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "array-same-gap-insert:upstream->javascript:javascript-first",
  );
  item.evidence.submissions.unshift({
    author: "upstream",
    outerSequenceNumber: 7,
    innerIndex: 0,
    referenceSequenceNumber: 6,
    revision: 99,
    originatorId: "bootstrap-upstream",
    allocations: [],
  });
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.evidence = structuredClone(item.evidence);
  assert.equal(validateInteropReport(report, expected), report);
});

test("array move families require exact retained object survival", async () => {
  for (const [id, retainedObjectReferences] of [
    ["array-move-child-edit:upstream->javascript:upstream-first", [false, false]],
    ["array-move-delete:upstream->javascript:javascript-first", [false, false]],
    ["array-move-delete:upstream->javascript:upstream-first", [true, true]],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.deterministic.find((candidate) => candidate.id === id);
    item.evidence.array.retainedObjectReferences = retainedObjectReferences;
    expected.artifacts.get(item.artifacts[0]).claim.measured.evidence =
      structuredClone(item.evidence);
    assert.throws(
      () => validateInteropReport(report, expected),
      /retained object references/i,
      id,
    );
  }
});

test("the acceptance report requires all nine map reload cells", async () => {
  const { expected, report } = await validFixture();
  delete report.mapReload.upstream.javascript;
  assert.throws(() => validateInteropReport(report, expected),
    /map summary interop needs all three readers/i);
});

test("the acceptance report requires every schema section", async () => {
  for (const section of [
    "schemaCompatibility",
    "schemaRaces",
    "schemaReconnect",
    "schemaReloadMatrix",
    "schemaTailReloadMatrix",
  ]) {
    const { expected, report } = await validFixture();
    delete report[section];
    assert.throws(
      () => validateInteropReport(report, expected),
      new RegExp(section),
    );
  }
});

test("schema sections reject missing coverage and empty observations", async () => {
  for (const [label, mutate] of [
    ["missing target", (report) => report.schemaCompatibility.pop()],
    ["missing race ordering", (report) => {
      report.schemaRaces = report.schemaRaces.filter(
        ({ family, order }) =>
          !(family === "schema-data" && order === "competitor-first"),
      );
    }],
    ["missing writer reader cell", (report) => {
      delete report.schemaReloadMatrix.javascript.erlang;
    }],
    ["zero observations", (report) => {
      report.schemaReconnect[0].observations = [];
    }],
    ["skipped required cell", (report) => {
      report.schemaReloadMatrix.erlang.upstream.skipped = true;
    }],
  ]) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(() => validateInteropReport(report, expected), undefined, label);
  }
});

test("schema evidence rejects missing, mismatched, and contradictory artifacts", async () => {
  {
    const { expected, report } = await validFixture();
    report.schemaRaces[0].artifacts = ["evidence/does-not-exist.json"];
    assert.throws(() => validateInteropReport(report, expected),
      /unverified artifact/i);
  }
  for (const [label, mutate] of [
    ["run", (claim) => { claim.runId = "another-run"; }],
    ["subject", (claim) => { claim.subject = "another-subject"; }],
    ["document", (claim) => { claim.documentId = "another-document"; }],
    ["result", (claim) => {
      claim.result.observations[0].documentHealthy = false;
    }],
  ]) {
    const { artifacts, expected, owned, report } = await validFixture();
    const references = [...artifacts.keys()];
    const reference = report.schemaRaces.find(
      ({ family }) => family === "schema-schema",
    ).artifacts[0];
    const claim = structuredClone(artifacts.get(reference).claim);
    mutate(claim);
    await writeFile(join(owned, reference), `${JSON.stringify(claim)}\n`);
    const evidence = await createArtifactEvidence(owned, references);
    assert.throws(() => validateInteropReport(report, {
      ...expected,
      artifacts: evidence,
    }), undefined, label);
  }
});

test("schema evidence requires substantive checkpoints and identities", async () => {
  for (const [label, mutate] of [
    ["rollback checkpoint", (report) => {
      delete report.schemaRaces.find(
        ({ family }) => family === "schema-schema",
      ).observations[0].rollback;
    }],
    ["reconnect revisions", (report) => {
      report.schemaReconnect[0].observations[0].originalRevisions = [];
    }],
    ["reload version", (report) => {
      delete report.schemaReloadMatrix.upstream.javascript
        .observations[0].loadedVersion;
    }],
    ["reload instance", (report) => {
      delete report.schemaReloadMatrix.upstream.javascript
        .observations[0].readerInstanceId;
    }],
    ["contradictory stored schema", (report) => {
      report.schemaReloadMatrix.upstream.javascript
        .observations[0].pendingStoredState.schema.content = "{\"wrong\":true}";
    }],
  ]) {
    const { expected, report } = await validFixture();
    mutate(report);
    assert.throws(() => validateInteropReport(report, expected), undefined, label);
  }
});

test("schema validators reject coordinated report and artifact false positives", async () => {
  for (const [label, select, mutate] of [
    ["empty accepted reconnect commits", (report) => report.schemaReconnect[0],
      (observation) => { observation.acceptedCommits = []; }],
    ["wrong reconnect original operation", (report) => report.schemaReconnect[0],
      (observation) => {
        observation.originalOperations[1].payload[0].data.value = 999;
      }],
    ["fictitious reconnect mapping", (report) => report.schemaReconnect[0],
      (observation) => {
        observation.acceptedMappings[0].acceptedRevision = "invented";
      }],
    ["erased reconnect changesets", (report) => report.schemaReconnect[0],
      (observation) => {
        observation.acceptedCommits[0].changeset = [];
        observation.acceptedCommits[1].changeset = [];
      }],
    ["rollback payload is not empty",
      (report) => report.schemaRaces.find(({ family }) => family === "schema-schema"),
      (observation) => {
        const loser = observation.rollback.observations.find(
          ({ implementation }) => implementation === observation.losingAuthor,
        );
        loser.history.pending[0].changeset.raw =
          { changes: [{ type: "data", innerChange: { invented: true } }] };
      }],
    ["empty fresh reader history",
      (report) => report.schemaReloadMatrix.upstream.javascript,
      (observation) => { observation.freshLoadCheckpoint.history.trunk = []; }],
    ["wrong retained peer",
      (report) => report.schemaReloadMatrix.upstream.javascript,
      (observation) => { observation.retainedPeerAuthor = "erlang"; }],
    ["wrong pending operation",
      (report) => report.schemaReloadMatrix.upstream.javascript,
      (observation) => {
        observation.pendingWriterCheckpoint.history.pending[0] = {
          revision: "wrong",
          originatorId: "wrong",
          changeset: { changeCount: 1, raw: { changes: [{ type: "data" }] } },
        };
      }],
    ["unrelated tree request",
      (report) => report.schemaReloadMatrix.upstream.javascript,
      (observation) => { observation.selectedTreeRequests = ["unrelated-tree"]; }],
    ["unrelated blob request",
      (report) => report.schemaReloadMatrix.upstream.javascript,
      (observation) => { observation.selectedBlobRequests = ["unrelated-blob"]; }],
  ]) {
    const { expected, owned, report } = await validFixture();
    const item = select(report);
    const observation = item.observations[0];
    mutate(observation);
    for (const reference of item.artifacts) {
      const claim = structuredClone(expected.artifacts.get(reference).claim);
      claim.result = item.writer === undefined
        ? structuredClone(observation)
        : Object.fromEntries(Object.entries(structuredClone(item))
          .filter(([name]) => name !== "artifacts"));
      await writeFile(join(owned, reference), `${JSON.stringify(claim)}\n`);
    }
    const artifacts = await createArtifactEvidence(
      owned,
      [...expected.artifacts.keys()],
    );
    assert.throws(() => validateInteropReport(report, {
      ...expected,
      artifacts,
    }), undefined, label);
  }
});

for (const [label, changeset] of [
  ["empty raw history", { changeCount: 1, raw: [] }],
  ["invented structured history", {
    changeCount: 1,
    raw: { changes: [{ type: "invented" }] },
  }],
  ["invented textual history", {
    changeCount: 1,
    raw: "Changeset([DataChange(invented)])",
  }],
  ["unknown nested textual constructors", {
    changeCount: 1,
    raw: 'Changeset([DataChange(Changeset(ChangeData('
      + 'Invented(#("score", OptionalField(Bogus())), NumberValue(1000))'
      + ")))])",
  }],
  ["fabricated native constructor shortcuts", {
    changeCount: 1,
    raw: 'Changeset([DataChange(Changeset(ChangeData('
      + '[#("score", OptionalField(FieldChange()))], '
      + '[Build(AtomId(0), [NumberValue(1000)])])))])',
  }],
  ["history count mismatch", {
    changeCount: 2,
    raw: {
      changes: [{
        type: "schema",
        innerChange: { schema: { old: {}, new: { upgraded: true } } },
      }],
    },
  }],
]) {
  test(`post-upgrade reload rejects ${label}`, async () => {
    const { expected, owned, report } = await validFixture();
    const item = report.schemaReloadMatrix.upstream.javascript;
    const observation = item.observations[0];
    observation.freshLoadCheckpoint.history.trunk[0] = {
      revision: "invented",
      originatorId: "invented",
      changeset,
    };
    observation.beforeContinuation.history.trunk[0] =
      structuredClone(observation.freshLoadCheckpoint.history.trunk[0]);
    for (const reference of item.artifacts) {
      const claim = structuredClone(expected.artifacts.get(reference).claim);
      claim.result = Object.fromEntries(Object.entries(structuredClone(item))
        .filter(([name]) => name !== "artifacts"));
      await writeFile(join(owned, reference), `${JSON.stringify(claim)}\n`);
    }
    const artifacts = await createArtifactEvidence(
      owned,
      [...expected.artifacts.keys()],
    );
    assert.throws(
      () => validateInteropReport(report, { ...expected, artifacts }),
      {
        name: "AssertionError",
        message: /post-upgrade fresh-reader history contains an? (?:empty|invalid|mismatched) operation/i,
      },
    );
  });
}

test("the acceptance report requires all nine array reload cells", async () => {
  const { expected, report } = await validFixture();
  delete report.arrayReload.upstream.javascript;
  assert.throws(() => validateInteropReport(report, expected),
    /array summary interop needs all three readers/i);
});

test("array scenarios cannot bypass evidence checks by changing profile", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "array-move-child-edit:upstream->javascript:upstream-first",
  );
  item.profile = "object";
  item.evidence.array.retainedObjectReferences = [false, false];
  expected.artifacts.get(item.artifacts[0]).claim.measured.evidence =
    structuredClone(item.evidence);
  assert.throws(
    () => validateInteropReport(report, expected),
    /deterministic profile changed/i,
  );
});

test("the acceptance report rejects one missing required array scenario cell", async () => {
  const { expected, report } = await validFixture();
  const index = report.deterministic.findIndex(({ profile }) => profile === "array");
  assert(index >= 0);
  report.deterministic.splice(index, 1);
  assert.throws(() => validateInteropReport(report, expected),
    /deterministic results/i);
});

test("single-author algebra cells do not invent pending state", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "optional-set-clear:repeated-clear:upstream",
  );
  const optimistic = item.checkpoints.find(({ stage }) => stage === "intermediate");
  for (const observation of optimistic.observations) {
    observation.pendingTreeCount = 0;
    observation.inflightSubmissionCount = 0;
  }
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.checkpoints = structuredClone(item.checkpoints);
  assert.equal(validateInteropReport(report, expected), report);
});

test("only native detached authors require two distinct refreshers", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "detached-child-reconciliation:upstream",
  );
  item.evidence.retained.refreshers = [[1, 2]];
  const optimistic = item.checkpoints.find(({ stage }) => stage === "intermediate");
  for (const observation of optimistic.observations) {
    observation.pendingTreeCount = 0;
    observation.inflightSubmissionCount = 0;
  }
  const upstream = optimistic.observations.find(
    ({ implementation }) => implementation === "upstream",
  );
  upstream.inflightSubmissionCount = 1;
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.checkpoints = structuredClone(item.checkpoints);
  claim.measured.evidence = structuredClone(item.evidence);
  assert.equal(validateInteropReport(report, expected), report);
});

test("decoded submissions require native batch IDs without inventing upstream IDs", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "independent-scalar:upstream->javascript",
  );
  const upstream = item.evidence.submissions.find(
    ({ author }) => author === "upstream",
  );
  delete upstream.batchId;
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.evidence = structuredClone(item.evidence);
  assert.equal(validateInteropReport(report, expected), report);

  const native = item.evidence.submissions.find(
    ({ author }) => author === "javascript",
  );
  delete native.batchId;
  claim.measured.evidence = structuredClone(item.evidence);
  assert.throws(() => validateInteropReport(report, expected));
});

test("native batch ID omission requires wire-proven allocations without local IDs", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ id }) => id === "independent-scalar:upstream->javascript",
  );
  const native = item.evidence.submissions.find(({ author }) => author === "javascript");
  delete native.batchId;
  native.innerIndex = 1;
  native.revision = 515;
  native.originatorId = "8fa072d2-0719-4913-bd01-55a91d00becc";
  native.allocations = [{ sessionId: native.originatorId, first: 2, last: 3 }];
  native.changeset = [{ data: { changes: [] } }];
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.evidence = structuredClone(item.evidence);
  const message = {
    type: "op",
    sequenceNumber: native.outerSequenceNumber,
    referenceSequenceNumber: native.referenceSequenceNumber,
    clientId: "native-allocation-client",
    clientSequenceNumber: 2,
    metadata: { groupedOpCount: 2 },
    contents: {
      type: "groupedBatch",
      contents: [
        {
          contents: {
            type: "idAllocation",
            contents: {
              sessionId: native.originatorId,
              ids: { firstGenCount: 2, count: 2, localIdRanges: [] },
            },
          },
          metadata: { batch: true },
        },
        {
          contents: {
            type: "component",
            contents: {
              address: "A",
              contents: {
                type: "op",
                content: {
                  address: "_C",
                  contents: {
                    version: 7,
                    revision: native.revision,
                    originatorId: native.originatorId,
                    changeset: native.changeset,
                  },
                },
              },
            },
          },
          metadata: { batch: false },
        },
      ],
    },
  };
  claim.raw.history = [message];
  claim.raw.gates.javascript.handshakes = [{ clientId: message.clientId }];
  assert.equal(validateInteropReport(report, expected), report);
  for (const mutate of [
    (copy) => { copy.contents.contents[0].contents.contents.ids.localIdRanges = [[2, 3]]; },
    (copy) => { delete copy.contents.contents[0].contents.contents.ids.localIdRanges; },
    (copy) => { copy.clientId = "unrelated-client"; },
    (copy) => { copy.referenceSequenceNumber += 1; },
    (copy) => { copy.contents.contents[1].contents.contents.contents.content.contents.revision += 1; },
    (copy) => { copy.contents.contents[0].contents.contents.ids.count += 1; },
    (copy) => { copy.metadata.batchId = "claimed-elsewhere"; },
  ]) {
    const changed = structuredClone(message);
    mutate(changed);
    claim.raw.history = [changed];
    assert.throws(() => validateInteropReport(report, expected));
  }
  claim.raw.history = [message, structuredClone(message)];
  assert.throws(() => validateInteropReport(report, expected));
  const allocations = native.allocations;
  native.allocations = [];
  claim.measured.evidence = structuredClone(item.evidence);
  for (const field of ["sessionId", "firstGenCount", "count"]) {
    const changed = structuredClone(message);
    if (field === "sessionId") delete changed.contents.contents[0].contents.contents.sessionId;
    else delete changed.contents.contents[0].contents.contents.ids[field];
    claim.raw.history = [changed];
    assert.throws(() => validateInteropReport(report, expected),
      `Malformed ${field} must not disappear into an empty allocation projection`);
  }
  native.allocations = allocations;
  claim.measured.evidence = structuredClone(item.evidence);
  for (const clientId of [undefined, null, "", 7]) {
    const changed = structuredClone(message);
    if (clientId === undefined) delete changed.clientId;
    else changed.clientId = clientId;
    claim.raw.history = [changed];
    claim.raw.gates.javascript.handshakes = clientId === undefined
      ? [{}] : [{ clientId }];
    assert.throws(() => validateInteropReport(report, expected),
      /invalid decoded submission/,
      `Malformed client ID ${String(clientId)} must not authenticate a native omission`);
  }
  claim.raw.history = [message];
  claim.raw.gates.javascript.handshakes = [{ clientId: message.clientId }];
  assert.equal(validateInteropReport(report, expected), report);
});

test("grouped commit indexes stay consecutive after allocation entries", async () => {
  const { expected, report } = await validFixture();
  const item = report.deterministic.find(
    ({ family, authors }) =>
      family === "grouped-commits" && authors[0] === "upstream",
  );
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.evidence = structuredClone(item.evidence);
  assert.equal(validateInteropReport(report, expected), report);

  item.evidence.grouped.commits.forEach((commit, index) => {
    commit.innerIndex = index;
  });
  claim.measured.evidence = structuredClone(item.evidence);
  assert.throws(() => validateInteropReport(report, expected));

  item.evidence.grouped.commits.forEach((commit, index) => {
    commit.innerIndex = index + 1;
  });
  item.evidence.grouped.commits[1].innerIndex = 3;
  claim.measured.evidence = structuredClone(item.evidence);
  assert.throws(() => validateInteropReport(report, expected));
});

test("seeded evidence requires actual identities and accepted submissions", async () => {
  for (const mutation of ["identity", "submission"]) {
    const { expected, report } = await validFixture();
    const item = report.seeded[0];
    const claim = expected.artifacts.get(item.artifacts[0]).claim.measured;
    if (mutation === "identity") {
      delete item.identityMapping.erlang;
      delete claim.identityMapping.erlang;
    } else {
      item.evidence.submissions = item.evidence.submissions.filter(
        ({ author }) => author !== "erlang",
      );
      claim.evidence.submissions = structuredClone(item.evidence.submissions);
    }
    assert.throws(() => validateInteropReport(report, expected), undefined, mutation);
  }
});

test("seeded release evidence matches every generated action and sequenced commit", async () => {
  for (const [name, mutate] of [
    ["missing release", (item) => { item.evidence.releases.pop(); }],
    ["changed action order", (item) => { item.evidence.releases[0].order = "reverse"; }],
    ["unknown accepted sequence", (item) => {
      item.evidence.releases.find(({ direction }) => direction === "outbound")
        .acceptedSequenceNumbers = [999];
    }],
    ["wrong accepted commit count", (item) => {
      item.evidence.releases.find(({ direction }) => direction === "outbound")
        .acceptedCommitCount = 2;
    }],
    ["release before prior acceptance", (item) => {
      const outbound = item.evidence.releases.filter(
        ({ direction }) => direction === "outbound",
      );
      outbound[1].afterSequence = outbound[0].acceptedSequenceNumbers[0] - 1;
    }],
    ["native omitted delivered sequence", (item) => {
      item.evidence.releases.find(({ direction, author }) =>
        direction === "inbound" && author !== "upstream")
        .deliveredSequenceNumbers.pop();
    }],
    ["upstream did not receive accepted sequence", (item) => {
      item.evidence.releases.find(({ direction, author }) =>
        direction === "inbound" && author === "upstream")
        .receivedThrough = 0;
    }],
  ]) {
    const { expected, report } = await validFixture();
    const item = report.seeded.find(({ actions }) =>
      actions.some(({ type, direction, author }) =>
        type === "release" && direction === "inbound" && author === "upstream"));
    mutate(item);
    const claim = expected.artifacts.get(item.artifacts[0]).claim;
    claim.measured.evidence = structuredClone(item.evidence);
    assert.throws(() => validateInteropReport(report, expected), undefined, name);
  }
});

test("reload retained evidence contains the restored detached point", async () => {
  const { expected, report } = await validFixture();
  const item = report.reload.upstream.javascript;
  item.retained.removed[0][2].fields.x[0].value = 41;
  const claim = expected.artifacts.get(item.artifacts[0]).claim;
  claim.measured.retained.removed[0][2].fields.x[0].value = 41;
  assert.throws(() => validateInteropReport(report, expected));
});

test("reload evidence proves applied native replay and resubmission identity", async () => {
  {
    const { expected, report } = await validFixture();
    const item = report.reload.upstream.javascript;
    const claim = expected.artifacts.get(item.artifacts[0]).claim;
    claim.raw.load.handshakes[0].initialMessageSequenceNumbers =
      [1, item.snapshotSequenceNumber];
    assert.throws(() => validateInteropReport(report, expected));
  }
  {
    const { expected, report } = await validFixture();
    const item = report.reload.javascript.upstream;
    delete item.retained.writerIdentity.resubmissions[0].referenceSequenceNumber;
    const claim = expected.artifacts.get(item.artifacts[0]).claim;
    delete claim.measured.retained.writerIdentity.resubmissions[0]
      .referenceSequenceNumber;
    assert.throws(() => validateInteropReport(report, expected));
  }
});

test("partial, stale, and synthetic-shaped evidence cannot pass", async () => {
  const { expected, report } = await validFixture();
  const mutations = [
    ["missing deterministic cell", (copy) => copy.deterministic.pop()],
    ["duplicate deterministic cell", (copy) => {
      copy.deterministic[1] = structuredClone(copy.deterministic[0]);
    }],
    ["unknown deterministic cell", (copy) => {
      copy.deterministic[0].id = "unknown";
    }],
    ["stale run", (copy) => { copy.runId = "stale"; }],
    ["wrong profile", (copy) => {
      copy.profile.container.runtimeOptions.enableRuntimeIdCompressor = "off";
    }],
    ["wrong reference pin", (copy) => { copy.reference.version = "3.2.0"; }],
    ["wrong service pin", (copy) => { copy.service.revision = "stale"; }],
    ["stale service evidence", (copy) => { copy.service.runId = "stale"; }],
    ["absent native target", (copy) => { delete copy.corpus.erlang; }],
    ["reused reload reader", (copy) => {
      copy.reload.javascript.erlang.readerInstanceId =
        copy.reload.javascript.javascript.readerInstanceId;
    }],
    ["wrong loaded version", (copy) => {
      copy.reload.upstream.javascript.loadedVersion = "other";
    }],
    ["missing selected summary consumption", (copy) => {
      copy.reload.upstream.javascript.selectedSummaryRequests = [];
    }],
    ["missing tail", (copy) => {
      copy.reload.upstream.javascript.dataEditSequenceNumber =
        copy.reload.upstream.javascript.snapshotSequenceNumber;
    }],
    ["no continuation peer", (copy) => {
      copy.reload.upstream.javascript.peerObservedEdit = false;
    }],
    ["origin replay", (copy) => {
      copy.reload.upstream.javascript.replayStartSequenceNumber = 0;
    }],
    ["writer head changed", (copy) => {
      copy.reload.upstream.javascript.writerVersionAfterLoad = "other";
    }],
    ["missing retained identity", (copy) => {
      delete copy.reload.upstream.javascript.retained.writerIdentity;
    }],
    ["reload artifact measured payload differs", (copy, fixtureExpected) => {
      const reference = copy.reload.upstream.javascript.artifacts[0];
      fixtureExpected.artifacts.get(reference).claim.measured.loadedVersion = "other";
    }],
    ["nonzero pending count", (copy) => {
      copy.seeded[0].checkpoints.find(({ label }) => label === "settled")
        .observations[0].pendingTreeCount = 1;
    }],
    ["skip", (copy) => { copy.skipped.push("seeded:0"); }],
    ["divergence", (copy) => { copy.divergences.push({ path: "$.title" }); }],
    ["omitted intermediate observation", (copy) => {
      copy.deterministic[0].checkpoints =
        copy.deterministic[0].checkpoints.filter(({ stage }) => stage !== "intermediate");
    }],
    ["omitted initial common barrier", (copy) => {
      copy.deterministic[0].checkpoints =
        copy.deterministic[0].checkpoints.filter(({ label }) => label !== "initial");
    }],
    ["omitted whole tree", (copy) => {
      delete copy.deterministic[0].checkpoints[0].observations[0].wholeTree;
    }],
    ["omitted reconnect retry trace", (copy) => {
      const observation = copy.deterministic[0].checkpoints[0].observations.find(
        ({ implementation }) => implementation !== "upstream",
      );
      delete observation.reconnectRetries;
    }],
    ["zero corpus execution", (copy) => {
      copy.corpus.javascript.executedCount = 0;
    }],
    ["wrong corpus command", (_copy, expected) => {
      const artifact = expected.artifacts.get("evidence/corpus-javascript.json");
      artifact.claim.command = [
        "gleam", "test", "--target", "javascript",
        "--", "--filter=shared_tree",
      ];
    }],
    ["unsanitized raw reconnect retry trace", (copy, expected) => {
      const artifact = expected.artifacts.get(copy.deterministic[0].artifacts[0]);
      artifact.claim.raw.gates.javascript.reconnectRetries = [{
        attempt: 1,
        code: "connection-failed",
        operation: "await-synced",
        message: "channel connect failed: Transport(Timeout)",
        stack: "secret path",
      }];
    }],
    ["changed reconnect retry trace", (copy, expected) => {
      const item = copy.deterministic[0];
      const timeout = {
        attempt: 1,
        code: "connection-failed",
        operation: "await-synced",
        message: "channel connect failed: Transport(Timeout)",
      };
      const closed = {
        ...timeout,
        message: 'channel connect failed: Transport(StreamError("Closed"))',
      };
      item.checkpoints[1].observations.find(
        ({ implementation }) => implementation === "javascript",
      ).reconnectRetries = [timeout];
      item.checkpoints[2].observations.find(
        ({ implementation }) => implementation === "javascript",
      ).reconnectRetries = [closed];
      const artifact = expected.artifacts.get(item.artifacts[0]).claim;
      artifact.measured.checkpoints = structuredClone(item.checkpoints);
      artifact.raw.gates.javascript.reconnectRetries = [closed];
    }],
    ["missing decoded allocation", (copy) => {
      for (const submission of copy.deterministic[0].evidence.submissions) {
        submission.allocations = [];
      }
    }],
    ["collapsed grouped commits", (copy) => {
      copy.deterministic.find(({ family, authors }) =>
        family === "grouped-commits" && authors[0] === "upstream")
        .evidence.grouped.commits = [{ innerIndex: 0, revision: 0, originatorId: "upstream" }];
    }],
    ["missing retained observation", (copy) => {
      delete copy.deterministic.find(
        ({ family }) => family === "detached-child-reconciliation",
      ).evidence.retained;
    }],
    ["artifact measured payload differs", (copy, fixtureExpected) => {
      const reference = copy.deterministic[0].artifacts[0];
      fixtureExpected.artifacts.get(reference).claim.measured.authorCoverage = [];
    }],
    ["duplicate seeded index", (copy) => { copy.seeded[1].index = 0; }],
    ["fewer seeded schedules", (copy) => { copy.seeded.pop(); }],
    ["incomplete seeded producer", (copy) => {
      copy.seededAccounting.executed = 299;
    }],
    ["missing seeded accounting", (copy) => {
      delete copy.seededAccounting;
    }],
    ["missing measured author", (copy) => {
      copy.seeded[0].authorCoverage = ["upstream", "javascript"];
    }],
    ["missing seeded identity", (copy, fixtureExpected) => {
      delete copy.seeded[0].identityMapping.erlang;
      const reference = copy.seeded[0].artifacts[0];
      delete fixtureExpected.artifacts.get(reference).claim.measured
        .identityMapping.erlang;
    }],
    ["missing seeded accepted submission", (copy, fixtureExpected) => {
      copy.seeded[0].evidence.submissions =
        copy.seeded[0].evidence.submissions.filter(
          ({ author }) => author !== "erlang",
        );
      const reference = copy.seeded[0].artifacts[0];
      fixtureExpected.artifacts.get(reference).claim.measured.evidence.submissions =
        structuredClone(copy.seeded[0].evidence.submissions);
    }],
    ["missing seeded local branch evidence", (copy) => {
      delete copy.seeded[0].localBranches;
    }],
    ["missing held transaction accepted operation", (copy, fixtureExpected) => {
      const transaction = copy.seeded
        .flatMap(({ transactions }) => transactions)
        .find(({ outcome }) => outcome === "committed");
      transaction.acceptedOperation = null;
      const owner = copy.seeded.find(({ transactions }) =>
        transactions.includes(transaction));
      const reference = owner.artifacts[0];
      fixtureExpected.artifacts.get(reference).claim.measured.transactions =
        structuredClone(owner.transactions);
    }],
    ["changed seeded expansion", (copy) => {
      copy.seeded[0].actions = [{ type: "checkpoint" }];
    }],
    ["stale seeded artifact", (copy, fixtureExpected) => {
      const reference = copy.seeded[0].artifacts[0];
      fixtureExpected.artifacts.get(reference).claim.measured.seed = 43;
    }],
    ["missing artifact", (copy) => {
      copy.deterministic[0].artifacts = ["evidence/missing.json"];
    }],
    ["irrelevant artifact", (copy) => {
      copy.deterministic[0].artifacts = copy.seeded[0].artifacts;
    }],
    ["wrong failure stage", (copy) => {
      copy.failures[0].stage = "summary-load";
    }],
    ["wrong failure code", (copy) => {
      copy.failures[0].typedError.code = "other";
    }],
    ["unrelated failure diagnostic", (copy) => {
      copy.failures[0].typedError.message = "unavailable service";
    }],
    ["wrong refusal client state", (copy) => {
      copy.failures[0].clientState = "never-ready";
    }],
    ["local refusal emitted an event", (copy) => {
      copy.failures[0].after.events.push({ kind: "changed" });
    }],
    ["partial local refusal", (copy) => {
      copy.failures[0].after.root.title = "changed";
    }],
  ];
  for (const [name, mutate] of mutations) {
    const copy = structuredClone(report);
    const expectedCopy = {
      ...expected,
      artifacts: new Map([...expected.artifacts].map(([reference, artifact]) =>
        [reference, structuredClone(artifact)])),
    };
    mutate(copy, expectedCopy);
    assert.throws(() => validateInteropReport(copy, expectedCopy), undefined, name);
  }
  assert.throws(() => validateInteropReport(report, {
    ...expected,
    artifacts: new Map([[report.service.preflightArtifact, {
      path: join(expected.artifactDirectory, report.service.preflightArtifact),
      size: 20,
    }]]),
  }), /verified artifact evidence/);
});

test("seeded artifacts project local branch evidence", async () => {
  const { expected, report } = await validFixture();
  assert.doesNotThrow(() => validateInteropReport(report, expected));
});

test("seeded lifecycle accepts cumulative checkpoint event snapshots", async () => {
  const { expected, report } = await validFixture();
  const owner = report.seeded.find(({ undoRedo }) =>
    undoRedo.some(({ type }) => type === "undo"));
  const author = owner.undoRedo.find(({ type }) => type === "undo").author;
  const finalObservation = owner.checkpoints.at(-1).observations.find(
    ({ implementation }) => implementation === author,
  );
  const earlierObservation = owner.checkpoints.at(-2).observations.find(
    ({ implementation }) => implementation === author,
  );
  earlierObservation.commits ??= [];
  earlierObservation.commits.push(...structuredClone(
    finalObservation.commits.filter(({ kind }) =>
      ["Undo", "Redo"].includes(kind)),
  ).map((event) => ({
    ...event,
    eventId: event.eventId + 100,
    actionId: `${event.actionId}:snapshot-alias`,
  })));
  const artifact = expected.artifacts.get(owner.artifacts[0]).claim;
  artifact.measured.checkpoints = structuredClone(owner.checkpoints);
  artifact.raw.checkpoints = structuredClone(owner.checkpoints);
  assert.doesNotThrow(() => validateInteropReport(report, expected));
});

test("seeded committed transactions require an accepted operation", async () => {
  const { expected, report } = await validFixture();
  const owner = report.seeded.find(({ transactions }) =>
    transactions.some(({ outcome }) => outcome === "committed"));
  const transaction = owner.transactions.find(
    ({ outcome }) => outcome === "committed",
  );
  transaction.acceptedOperation = null;
  expected.artifacts.get(owner.artifacts[0]).claim.measured.transactions =
    structuredClone(owner.transactions);
  assert.throws(
    () => validateInteropReport(report, expected),
    /accepted operation/,
  );
});

test("seeded transaction rejects a fabricated revision against unchanged raw traffic", async () => {
  const { expected, report } = await validFixture();
  const owner = report.seeded.find(({ transactions }) =>
    transactions.some(({ outcome }) => outcome === "committed"));
  const transaction = owner.transactions.find(
    ({ outcome }) => outcome === "committed",
  );
  transaction.commitRevision = "never-authored";
  transaction.acceptedOperation = {
    ...transaction.acceptedOperation,
    revision: "never-authored",
    outerSequenceNumber: 999999,
    innerIndex: 99,
  };
  expected.artifacts.get(owner.artifacts[0]).claim.measured.transactions =
    structuredClone(owner.transactions);
  assert.throws(
    () => validateInteropReport(report, expected),
    /raw accepted transaction|accepted changeset/,
  );
});

test("artifact evidence is nonempty, regular, and contained by the owned root", async () => {
  const owned = await temporaryDirectory("watershed-artifacts-");
  const outside = join(await temporaryDirectory("watershed-outside-"), "outside.json");
  await writeFile(outside, "{}");
  await writeFile(join(owned, "empty.json"), "");
  await symlink(outside, join(owned, "escape.json"));
  await assert.rejects(() => createArtifactEvidence(owned, ["../outside.json"]));
  await assert.rejects(() => createArtifactEvidence(owned, ["empty.json"]));
  await assert.rejects(() => createArtifactEvidence(owned, ["escape.json"]));
});

test("the committed profile is hashed and every compatibility pin is validated", async () => {
  const loaded = await loadInteropProfile(profilePath);
  assert.match(loaded.profileDigest, /^[0-9a-f]{64}$/);
  assert.equal(
    loaded.profileDigest,
    "29fe106785ec1705cd1ac4d45de8e88f9a6cc89487c3b7cd1df6ad65b318b1de",
  );
  assert.deepEqual(loaded.profile.reference, reference);
  assert.deepEqual(
    {
      implementation: loaded.profile.service.implementation,
      revision: loaded.profile.service.revision,
    },
    service,
  );
  assert.deepEqual(loaded.profile.supportedFeatures, [
    "fixed-object-schema",
    "primitive-leaves",
    "optional-string",
    "nested-object",
    "dynamic-map-schema",
    "per-key-map-edits",
    "recursive-map-values",
    "canonical-map-iteration",
    "bootstrap-map-handle",
    "recursive-array-values",
    "range-array-edits",
    "cross-array-moves",
    "identifier-fields",
    "identifier-defaults",
    "identifier-compression",
    "identifier-summary-reload",
    "grouped-batches",
    "gc-metadata",
    "strict-view-object-map-schema-evolution",
    "handle-valued-tree-leaves",
    "detached-shared-map-and-tree-creation",
    "implicit-attachment-graphs",
    "declared-cross-datastore-references",
    "retained-handle-routes",
    "new-alias-authoring",
    "declared-initial-container-layouts",
    "synchronous-single-tree-transactions",
    "stable-node-existence-constraints",
    "application-owned-revertibles",
    "default-undo-redo-commit-kinds",
    "runtime-local-handle-lifetime",
    "reconnect-with-live-handles",
    "object-map-array-move-transaction-undo-redo",
    "sequenced-commit-outcomes",
    "runtime-local-checkouts",
    "local-fork-rebase-merge",
    "checkout-scoped-transactions-and-revertibles",
    "branch-and-revertible-history-retention",
    "local-branch-reconnect",
    "merged-branch-summary-continuation",
  ]);
  assert.deepEqual(loaded.profile.excludedFeatures, [
    "array-schema-evolution",
    "staged-schema-upgrades",
    "unknown-field-view-adapters",
    "data-migrations",
    "additional-upstream-versions",
    "gc-sweep",
    "compressed-ops",
    "chunked-ops",
    "identifier-handles",
    "incremental-field-batch-chunks",
    "arbitrary-container-layouts",
    "tree-short-id",
    "identifier-index",
    "custom-identifier-global-uniqueness",
    "detached-node-builder",
    "uuidv5-healing",
    "blob-handles",
    "arbitrary-datastore-factories",
    "cross-container-handles",
    "production-authentication",
    "pending-state-disk-recovery",
    "richer-typed-handle-consumers",
    "persisted-undo-redo-stacks",
    "schema-undo",
    "remote-commit-undo",
    "undo-during-transactions",
    "cross-tree-atomic-undo",
    "custom-revert-metadata",
    "clone-to-view",
    "revert-to",
    "asynchronous-transactions",
    "cross-tree-transactions",
    "schema-upgrades-in-transactions",
    "no-change-constraints",
    "transaction-metadata",
    "transaction-post-processors",
    "shared-branches",
    "persisted-branches",
    "branch-wire-apis",
    "branch-schema-authoring",
    "cross-runtime-or-tree-merge",
    "portable-branch-handles-and-revertibles",
    "historical-checkouts",
    "async-cross-tree-transactions",
  ]);
  assert.deepEqual(loaded.profile.lifecycle, {
    nativeTargets: ["javascript", "erlang"],
    seed: 42,
    iterations: 300,
    reloadCells: 27,
    targetKinds: ["SharedMap", "SharedTree"],
    datastoreType: "org.watershed.shared-tree.m7.graph",
    cases: [
      "handle-leaves",
      "live-channel-attachment",
      "cross-datastore-attachment",
      "handle-transaction-branch",
      "handle-retention",
    ],
    requiredSections: [
      "handleValues",
      "channelAttachment",
      "datastoreAttachment",
      "handleTransactionBranch",
      "handleRetention",
      "handleReconnect",
      "handleReloadMatrix",
    ],
  });
  assert(!loaded.profile.excludedFeatures.includes("public-transactions"));
  assert(!loaded.profile.excludedFeatures.includes("undo-redo"));
  assert(!loaded.profile.excludedFeatures.includes("arrays"));
  assert(!loaded.profile.excludedFeatures.includes("maps-in-tree"));
  const directory = await temporaryDirectory("watershed-profile-");
  const profile = JSON.parse(await readFile(profilePath, "utf8"));
  for (const [name, mutate] of [
    ["reference", (copy) => { copy.reference.commit = "stale"; }],
    ["service", (copy) => { copy.service.revision = "stale"; }],
    ["service-policy", (copy) => {
      copy.service.driverPolicies.enableRestLess = false;
    }],
    ["runtime", (copy) => {
      copy.container.runtimeOptions.enableRuntimeIdCompressor = "off";
    }],
    ["summarizer-runtime", (copy) => {
      copy.container.summarizerRuntimeOptions.summaryOptions
        .summaryConfigOverrides.maxAckWaitTime = 1;
    }],
    ["schema", (copy) => { copy.container.treePath = "/wrong"; }],
    ["codec", (copy) => { copy.codecTree.children[0].version = 3; }],
    ["compressor", (copy) => { copy.compressorFormat.byteOrder = "BE"; }],
    ["lifecycle", (copy) => { copy.lifecycle.reloadCells = 26; }],
    ["lifecycle-sections", (copy) => { copy.lifecycle.requiredSections.pop(); }],
  ]) {
    const copy = structuredClone(profile);
    mutate(copy);
    const path = join(directory, `${name}.json`);
    await writeFile(path, JSON.stringify(copy));
    await assert.rejects(() => loadInteropProfile(path));
  }
});

test("CLI options accept only bounded acceptance or replay invocations", () => {
  assert.deepEqual(parseInteropOptions([], { cwd: repository }), {
    mode: "acceptance",
    profilePath,
    iterations: 300,
    seed: 42,
    outputDirectory: join(repository, "tools/shared-tree-oracle/.output/interop"),
    replayPath: undefined,
    externalFloodgate: false,
  });
  assert.deepEqual(parseInteropOptions([
    "--profile", "test/fixtures/shared_tree/profile.json",
    "--iterations", "300",
    "--seed", "42",
    "--output", "artifacts",
    "--external-floodgate",
  ], { cwd: repository }), {
    mode: "acceptance",
    profilePath,
    iterations: 300,
    seed: 42,
    outputDirectory: join(repository, "artifacts"),
    replayPath: undefined,
    externalFloodgate: true,
  });
  assert.deepEqual(parseInteropOptions([], { cwd: oracleDirectory }), {
    mode: "acceptance",
    profilePath,
    iterations: 300,
    seed: 42,
    outputDirectory: join(repository, "tools/shared-tree-oracle/.output/interop"),
    replayPath: undefined,
    externalFloodgate: false,
  });
  assert.deepEqual(parseInteropOptions([
    "--replay", "failure.json",
    "--output", "artifacts",
  ], { cwd: repository }), {
    mode: "replay",
    profilePath: undefined,
    iterations: undefined,
    seed: undefined,
    outputDirectory: join(repository, "artifacts"),
    replayPath: join(repository, "failure.json"),
    externalFloodgate: false,
  });
  for (const args of [
    ["--profile", "profile.json", "--iterations", "299", "--seed", "42"],
    ["--profile", "profile.json", "--iterations", "0", "--seed", "42"],
    ["--profile", "profile.json", "--iterations", "-1", "--seed", "42"],
    ["--profile", "profile.json", "--iterations", "300.5", "--seed", "42"],
    ["--profile", "profile.json", "--iterations", "abc", "--seed", "42"],
    ["--profile", "profile.json", "--iterations", "300", "--seed", "-1"],
    ["--profile", "profile.json", "--iterations", "300", "--seed", "4294967296"],
    ["--profile", "profile.json", "--iterations", "300", "--seed", "1.5"],
    ["--profile", "profile.json", "--iterations", "300", "--seed", "42", "--unknown"],
    ["--replay", "failure.json", "--iterations", "300"],
    ["--replay", "failure.json", "--profile", "profile.json"],
    ["--replay", "failure.json", "--external-floodgate"],
  ]) {
    assert.throws(() => parseInteropOptions(args, { cwd: repository }));
  }
});

test("the coordinator routes parsed defaults to the acceptance gate", async () => {
  const calls = [];
  const output = [];
  await runInteropCommand([], {
    cwd: oracleDirectory,
    runAcceptance: async (options) => {
      calls.push(options);
      return { reportPath: "/tmp/report.json", runId: "fresh-run", report: { ok: true } };
    },
    stdout: { write: (value) => output.push(value) },
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].profilePath, profilePath);
  assert.equal(calls[0].iterations, 300);
  assert.equal(calls[0].seed, 42);
  assert.equal(calls[0].externalFloodgate, false);
  assert.deepEqual(JSON.parse(output.join("")), {
    reportPath: "/tmp/report.json",
    runId: "fresh-run",
    report: { ok: true },
  });
});

test("the coordinator keeps complete nested results within the compact JSON output budget", async () => {
  const result = {
    reportPath: "/tmp/report.json",
    runId: "fresh-run",
    report: {
      rows: Array.from({ length: 64 }, () => ({
        sequenceNumber: 42,
        contents: { value: "point" },
      })),
    },
  };
  const output = [];
  assert.equal(await runInteropCommand([], {
    cwd: oracleDirectory,
    runAcceptance: async () => result,
    stdout: { write: (value) => output.push(value) },
  }), result);
  const emitted = output.join("");
  assert(Buffer.byteLength(emitted) <= 4096,
    "Reindenting nested proof expands the CLI output beyond its compact budget");
  assert.deepEqual(JSON.parse(emitted), result);
});

test("the coordinator prints specific and secondary diagnostic paths", async () => {
  const stderr = [];
  const error = Object.assign(new Error("seeded failure"), {
    failurePath: "/tmp/seeded-failure.json",
    coordinatorFailurePath: "/tmp/coordinator-failure.json",
  });
  await assert.rejects(() => runInteropCommand([], {
    cwd: oracleDirectory,
    runAcceptance: async () => { throw error; },
    stdout: { write() {} },
    stderr: { write: (value) => stderr.push(value) },
  }), (actual) => actual === error);
  assert.deepEqual(stderr, [
    "SharedTree interop failure: /tmp/seeded-failure.json\n",
    "SharedTree coordinator diagnostics: /tmp/coordinator-failure.json\n",
  ]);
});

test("corpus accounting accepts historical Gleam test summaries", () => {
  const summary = [
    "Running 417 tests",
    "Test Files: 142",
    "     Tests: 417 passed (417)",
  ].join("\n");
  assert.equal(parseTestCount(summary, "javascript"), 417);
  assert.equal(parseTestCount(
    `\u001b[2m\u001b[37m     Tests: \u001b[39m\u001b[22m`
      + `\u001b[92m417 passed\u001b[39m \u001b[90m(417)\u001b[39m`,
    "javascript",
  ), 417);
});

test("corpus accounting accepts Penlight summaries on both targets", () => {
  for (const target of ["javascript", "erlang"]) {
    assert.equal(parseTestCount(
      "\u001b[32m  417 passed · 0 failed · 1234 ms · coverage disabled\u001b[0m",
      target,
    ), 417);
    assert.equal(parseTestCount(
      "417 passed · 0 failed · 1234 ms · 85.5% coverage",
      target,
    ), 417);
  }
});

test("native corpus accounting rejects empty and incomplete runs", () => {
  for (const output of [
    "0 passed · 0 failed · 0 ms · coverage disabled",
    "1 passed · 1 failed · 1234 ms · coverage disabled",
    "Tests: 0 passed (0)",
    "Tests: 1 passed (2)",
    "1 tests, 1 failures",
    "No test summary was emitted",
    "✓ first_shared_tree_test",
    [
      "✓ first_shared_tree_test",
      "✗ second_shared_tree_test",
      "Tests: 1 passed, 1 failed (2)",
    ].join("\n"),
  ]) {
    for (const target of ["javascript", "erlang"]) {
      assert.throws(() => parseTestCount(output, target));
    }
  }
});

test("preflight profile comparison preserves the JSON Infinity encoding", async () => {
  const loaded = await loadInteropProfile(profilePath);
  const captured = structuredClone(loaded.profile);
  captured.container.runtimeOptions.compressionOptions.minimumBatchSizeInBytes =
    Infinity;
  captured.container.summarizerRuntimeOptions.compressionOptions
    .minimumBatchSizeInBytes = Infinity;
  assert.doesNotThrow(() => assertPreflightProfile(captured, loaded.profile));
  captured.container.runtimeOptions.enableRuntimeIdCompressor = "off";
  assert.throws(() => assertPreflightProfile(captured, loaded.profile));
});
