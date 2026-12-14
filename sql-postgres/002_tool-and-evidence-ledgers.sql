-- version: 002
-- name: tool-and-evidence-ledgers
-- PostgreSQL port: tool executions, route requests, contract snapshots, assets, configuration, QA fixtures and release evidence.

CREATE TABLE IF NOT EXISTS agent.toolexecutions (
  executionid TEXT NOT NULL,
  scope TEXT NOT NULL,
  toolname TEXT NOT NULL,
  source TEXT NOT NULL,
  status TEXT NOT NULL,
  startedutc TIMESTAMPTZ NOT NULL,
  durationms INTEGER NOT NULL,
  resultbytes BIGINT NOT NULL,
  argumentssha256 CHAR(64),
  errorcode TEXT,
  metadata JSONB,
  recordedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pk_toolexecutions PRIMARY KEY (scope, executionid)
);

CREATE INDEX IF NOT EXISTS ix_toolexecutions_scope_started
  ON agent.toolexecutions (scope, startedutc DESC);

CREATE TABLE IF NOT EXISTS agent.routerequests (
  requestid BIGSERIAL PRIMARY KEY,
  routeid TEXT NOT NULL,
  scope TEXT NOT NULL,
  publicmodel TEXT NOT NULL,
  upstreammodel TEXT NOT NULL,
  stream BOOLEAN NOT NULL,
  status TEXT NOT NULL,
  failurecode TEXT,
  startedutc TIMESTAMPTZ NOT NULL,
  durationms INTEGER NOT NULL,
  prompttokens BIGINT NOT NULL,
  completiontokens BIGINT NOT NULL,
  totaltokens BIGINT NOT NULL,
  modelrounds INTEGER NOT NULL,
  toolcalls INTEGER NOT NULL,
  approvalrequiredcount INTEGER NOT NULL,
  attempts JSONB,
  metadata JSONB,
  recordedutc TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS ix_routerequests_scope_started
  ON agent.routerequests (scope, startedutc DESC);

CREATE TABLE IF NOT EXISTS agent.contractsnapshots (
  snapshotid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  component TEXT NOT NULL,
  contractversion INTEGER NOT NULL,
  toolcount INTEGER NOT NULL,
  digest CHAR(64),
  status TEXT NOT NULL,
  drift JSONB,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS ix_contractsnapshots_scope_component
  ON agent.contractsnapshots (scope, component, createdutc DESC);

CREATE TABLE IF NOT EXISTS agent.assets (
  assetid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  assetkey TEXT NOT NULL,
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  version TEXT NOT NULL,
  sha256 CHAR(64) NOT NULL,
  sizebytes BIGINT NOT NULL,
  relativepath TEXT,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_assets_scope_key UNIQUE (scope, assetkey)
);

CREATE TABLE IF NOT EXISTS agent.configurations (
  configid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  configkey TEXT NOT NULL,
  category TEXT NOT NULL,
  valuejson JSONB NOT NULL,
  schemaversion INTEGER NOT NULL,
  confighash CHAR(64) NOT NULL,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_configurations_scope_key UNIQUE (scope, configkey)
);

CREATE TABLE IF NOT EXISTS agent.qafixtures (
  fixtureid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  fixturekey TEXT NOT NULL,
  name TEXT NOT NULL,
  version TEXT NOT NULL,
  kind TEXT NOT NULL,
  payloadsha256 CHAR(64) NOT NULL,
  expectedsha256 CHAR(64) NOT NULL,
  active BOOLEAN NOT NULL,
  metadata JSONB NOT NULL,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_qafixtures_scope_key UNIQUE (scope, fixturekey)
);

CREATE TABLE IF NOT EXISTS agent.releaseevidence (
  evidenceid BIGSERIAL PRIMARY KEY,
  scope TEXT NOT NULL,
  evidencekey TEXT NOT NULL,
  app TEXT NOT NULL,
  version TEXT NOT NULL,
  environment TEXT NOT NULL,
  contractdigest CHAR(64) NOT NULL,
  status TEXT NOT NULL,
  testsummary JSONB NOT NULL,
  compatibility JSONB NOT NULL,
  artifacthashes JSONB NOT NULL,
  metadata JSONB,
  createdutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updatedutc TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_releaseevidence_scope_key UNIQUE (scope, evidencekey)
);

-- RecordToolExecution: upsert into toolexecutions, returns executionid
CREATE OR REPLACE FUNCTION agent.recordtoolexecution(
  executionid TEXT, scope TEXT, toolname TEXT, source TEXT, status TEXT,
  startedutc TIMESTAMPTZ, durationms INTEGER, resultbytes BIGINT,
  argumentssha256 TEXT DEFAULT NULL, errorcode TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS TEXT AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.toolexecutions WHERE toolexecutions.scope = recordtoolexecution.scope AND toolexecutions.executionid = recordtoolexecution.executionid) THEN
    UPDATE agent.toolexecutions
    SET toolname = recordtoolexecution.toolname,
        source = recordtoolexecution.source,
        status = recordtoolexecution.status,
        startedutc = recordtoolexecution.startedutc,
        durationms = recordtoolexecution.durationms,
        resultbytes = recordtoolexecution.resultbytes,
        argumentssha256 = recordtoolexecution.argumentssha256,
        errorcode = recordtoolexecution.errorcode,
        metadata = CASE WHEN recordtoolexecution.metadata IS NOT NULL THEN recordtoolexecution.metadata::jsonb ELSE NULL END,
        recordedutc = NOW()
    WHERE toolexecutions.scope = recordtoolexecution.scope AND toolexecutions.executionid = recordtoolexecution.executionid;
  ELSE
    INSERT INTO agent.toolexecutions
      (executionid, scope, toolname, source, status, startedutc, durationms, resultbytes, argumentssha256, errorcode, metadata)
    VALUES
      (recordtoolexecution.executionid, recordtoolexecution.scope, recordtoolexecution.toolname, recordtoolexecution.source,
       recordtoolexecution.status, recordtoolexecution.startedutc, recordtoolexecution.durationms, recordtoolexecution.resultbytes,
       recordtoolexecution.argumentssha256, recordtoolexecution.errorcode,
       CASE WHEN recordtoolexecution.metadata IS NOT NULL THEN recordtoolexecution.metadata::jsonb ELSE NULL END);
  END IF;
  RETURN recordtoolexecution.executionid;
END $$ LANGUAGE plpgsql;

-- RecordRouteRequest: insert into routerequests
CREATE OR REPLACE FUNCTION agent.recordrouterequest(
  routeid TEXT, scope TEXT, publicmodel TEXT, upstreammodel TEXT, stream BOOLEAN,
  status TEXT, failurecode TEXT DEFAULT NULL, startedutc TIMESTAMPTZ DEFAULT NULL, durationms INTEGER DEFAULT NULL,
  prompttokens BIGINT DEFAULT NULL, completiontokens BIGINT DEFAULT NULL, totaltokens BIGINT DEFAULT NULL,
  modelrounds INTEGER DEFAULT NULL, toolcalls INTEGER DEFAULT NULL, approvalrequiredcount INTEGER DEFAULT NULL,
  attempts TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS VOID AS $$
BEGIN
  INSERT INTO agent.routerequests
    (routeid, scope, publicmodel, upstreammodel, stream, status, failurecode, startedutc, durationms,
     prompttokens, completiontokens, totaltokens, modelrounds, toolcalls, approvalrequiredcount, attempts, metadata)
  VALUES
    (recordrouterequest.routeid, recordrouterequest.scope, recordrouterequest.publicmodel, recordrouterequest.upstreammodel,
     recordrouterequest.stream, recordrouterequest.status, recordrouterequest.failurecode, recordrouterequest.startedutc,
     recordrouterequest.durationms, recordrouterequest.prompttokens, recordrouterequest.completiontokens,
     recordrouterequest.totaltokens, recordrouterequest.modelrounds, recordrouterequest.toolcalls,
     recordrouterequest.approvalrequiredcount,
     CASE WHEN recordrouterequest.attempts IS NOT NULL THEN recordrouterequest.attempts::jsonb ELSE NULL END,
     CASE WHEN recordrouterequest.metadata IS NOT NULL THEN recordrouterequest.metadata::jsonb ELSE NULL END);
END $$ LANGUAGE plpgsql;

-- RecordContractSnapshot: insert into contractsnapshots, returns snapshotid
CREATE OR REPLACE FUNCTION agent.recordcontractsnapshot(
  scope TEXT, component TEXT, contractversion INTEGER, toolcount INTEGER,
  digest TEXT DEFAULT NULL, status TEXT DEFAULT NULL, drift TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS BIGINT AS $$
DECLARE
  new_id BIGINT;
BEGIN
  INSERT INTO agent.contractsnapshots (scope, component, contractversion, toolcount, digest, status, drift, metadata)
  VALUES (recordcontractsnapshot.scope, recordcontractsnapshot.component, recordcontractsnapshot.contractversion,
          recordcontractsnapshot.toolcount, recordcontractsnapshot.digest, recordcontractsnapshot.status,
          CASE WHEN recordcontractsnapshot.drift IS NOT NULL THEN recordcontractsnapshot.drift::jsonb ELSE NULL END,
          CASE WHEN recordcontractsnapshot.metadata IS NOT NULL THEN recordcontractsnapshot.metadata::jsonb ELSE NULL END)
  RETURNING snapshotid INTO new_id;
  RETURN new_id;
END $$ LANGUAGE plpgsql;

-- RecordAsset: upsert into assets
CREATE OR REPLACE FUNCTION agent.recordasset(
  scope TEXT, assetkey TEXT, kind TEXT, name TEXT, version TEXT,
  sha256 TEXT, sizebytes BIGINT, relativepath TEXT DEFAULT NULL, metadata TEXT DEFAULT NULL
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.assets WHERE assets.scope = recordasset.scope AND assets.assetkey = recordasset.assetkey) THEN
    UPDATE agent.assets
    SET kind = recordasset.kind,
        name = recordasset.name,
        version = recordasset.version,
        sha256 = recordasset.sha256,
        sizebytes = recordasset.sizebytes,
        relativepath = recordasset.relativepath,
        metadata = CASE WHEN recordasset.metadata IS NOT NULL THEN recordasset.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE assets.scope = recordasset.scope AND assets.assetkey = recordasset.assetkey;
  ELSE
    INSERT INTO agent.assets (scope, assetkey, kind, name, version, sha256, sizebytes, relativepath, metadata)
    VALUES (recordasset.scope, recordasset.assetkey, recordasset.kind, recordasset.name, recordasset.version,
            recordasset.sha256, recordasset.sizebytes, recordasset.relativepath,
            CASE WHEN recordasset.metadata IS NOT NULL THEN recordasset.metadata::jsonb ELSE NULL END);
  END IF;
END $$ LANGUAGE plpgsql;

-- PutConfiguration: upsert into configurations
CREATE OR REPLACE FUNCTION agent.putconfiguration(
  scope TEXT, configkey TEXT, category TEXT, valuejson TEXT,
  schemaversion INTEGER, confighash TEXT
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.configurations WHERE configurations.scope = putconfiguration.scope AND configurations.configkey = putconfiguration.configkey) THEN
    UPDATE agent.configurations
    SET category = putconfiguration.category,
        valuejson = putconfiguration.valuejson::jsonb,
        schemaversion = putconfiguration.schemaversion,
        confighash = putconfiguration.confighash,
        updatedutc = NOW()
    WHERE configurations.scope = putconfiguration.scope AND configurations.configkey = putconfiguration.configkey;
  ELSE
    INSERT INTO agent.configurations (scope, configkey, category, valuejson, schemaversion, confighash)
    VALUES (putconfiguration.scope, putconfiguration.configkey, putconfiguration.category,
            putconfiguration.valuejson::jsonb, putconfiguration.schemaversion, putconfiguration.confighash);
  END IF;
END $$ LANGUAGE plpgsql;

-- RegisterQaFixture: upsert into qafixtures
CREATE OR REPLACE FUNCTION agent.registerqafixture(
  scope TEXT, fixturekey TEXT, name TEXT, version TEXT, kind TEXT,
  payloadsha256 TEXT, expectedsha256 TEXT, active BOOLEAN, metadata TEXT
) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM agent.qafixtures WHERE qafixtures.scope = registerqafixture.scope AND qafixtures.fixturekey = registerqafixture.fixturekey) THEN
    UPDATE agent.qafixtures
    SET name = registerqafixture.name,
        version = registerqafixture.version,
        kind = registerqafixture.kind,
        payloadsha256 = registerqafixture.payloadsha256,
        expectedsha256 = registerqafixture.expectedsha256,
        active = registerqafixture.active,
        metadata = registerqafixture.metadata::jsonb,
        updatedutc = NOW()
    WHERE qafixtures.scope = registerqafixture.scope AND qafixtures.fixturekey = registerqafixture.fixturekey;
  ELSE
    INSERT INTO agent.qafixtures (scope, fixturekey, name, version, kind, payloadsha256, expectedsha256, active, metadata)
    VALUES (registerqafixture.scope, registerqafixture.fixturekey, registerqafixture.name, registerqafixture.version,
            registerqafixture.kind, registerqafixture.payloadsha256, registerqafixture.expectedsha256,
            registerqafixture.active, registerqafixture.metadata::jsonb);
  END IF;
END $$ LANGUAGE plpgsql;

-- RecordReleaseEvidence: upsert into releaseevidence, returns evidenceid
CREATE OR REPLACE FUNCTION agent.recordreleaseevidence(
  evidencekey TEXT, scope TEXT, app TEXT, version TEXT, environment TEXT,
  contractdigest TEXT, status TEXT, testsummary TEXT, compatibility TEXT,
  artifacthashes TEXT, metadata TEXT DEFAULT NULL
) RETURNS BIGINT AS $$
DECLARE
  new_id BIGINT;
BEGIN
  IF EXISTS (SELECT 1 FROM agent.releaseevidence WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey) THEN
    UPDATE agent.releaseevidence
    SET app = recordreleaseevidence.app,
        version = recordreleaseevidence.version,
        environment = recordreleaseevidence.environment,
        contractdigest = recordreleaseevidence.contractdigest,
        status = recordreleaseevidence.status,
        testsummary = recordreleaseevidence.testsummary::jsonb,
        compatibility = recordreleaseevidence.compatibility::jsonb,
        artifacthashes = recordreleaseevidence.artifacthashes::jsonb,
        metadata = CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END,
        updatedutc = NOW()
    WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey;
  ELSE
    INSERT INTO agent.releaseevidence
      (scope, evidencekey, app, version, environment, contractdigest, status, testsummary, compatibility, artifacthashes, metadata)
    VALUES
      (recordreleaseevidence.scope, recordreleaseevidence.evidencekey, recordreleaseevidence.app, recordreleaseevidence.version,
       recordreleaseevidence.environment, recordreleaseevidence.contractdigest, recordreleaseevidence.status,
       recordreleaseevidence.testsummary::jsonb, recordreleaseevidence.compatibility::jsonb,
       recordreleaseevidence.artifacthashes::jsonb,
       CASE WHEN recordreleaseevidence.metadata IS NOT NULL THEN recordreleaseevidence.metadata::jsonb ELSE NULL END);
  END IF;
  SELECT evidenceid INTO new_id
  FROM agent.releaseevidence
  WHERE releaseevidence.scope = recordreleaseevidence.scope AND releaseevidence.evidencekey = recordreleaseevidence.evidencekey;
  RETURN new_id;
END $$ LANGUAGE plpgsql;
