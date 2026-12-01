import { MigrationInterface, QueryRunner } from "typeorm";

/**
 * ReportModel's `reporter` and `reported` relations join on User.firebaseUid, so
 * TypeORM reads and writes "reporterFirebaseUid" / "reportedFirebaseUid".
 * Databases restored from the DigitalOcean prod dump still have the older
 * "reporterId" / "reportedId" names, which makes every report query fail.
 * Renames only where the old column exists and the new one doesn't, so it is a
 * no-op on databases that are already correct.
 */
const RENAMES = [
  { from: "reporterId", to: "reporterFirebaseUid" },
  { from: "reportedId", to: "reportedFirebaseUid" },
];

export class RenameReportUserColumns1796200000000 implements MigrationInterface {
  name = "RenameReportUserColumns1796200000000";

  public async up(queryRunner: QueryRunner): Promise<void> {
    for (const { from, to } of RENAMES) {
      await this.renameIfNeeded(queryRunner, from, to);
    }
  }

  /**
   * No-op: `up` changes nothing on databases that already had the right names,
   * so reversing it would break those. The old names match no current code.
   */
  public async down(): Promise<void> {
    return;
  }

  private async renameIfNeeded(
    queryRunner: QueryRunner,
    from: string,
    to: string,
  ): Promise<void> {
    const hasFrom = await queryRunner.hasColumn("Report", from);
    const hasTo = await queryRunner.hasColumn("Report", to);
    if (hasFrom && !hasTo) {
      await queryRunner.query(
        `ALTER TABLE "Report" RENAME COLUMN "${from}" TO "${to}"`,
      );
    }
  }
}
