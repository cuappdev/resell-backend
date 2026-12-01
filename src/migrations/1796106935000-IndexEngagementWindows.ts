import { MigrationInterface, QueryRunner } from "typeorm";

/**
 * Daily Picks and Trending count views and saves inside a recent time window.
 * The existing postViews index leads with postId, so a window filter on
 * createdAt alone scanned the whole table, and savedAt had no index at all.
 */
export class IndexEngagementWindows1796106935000 implements MigrationInterface {
  name = "IndexEngagementWindows1796106935000";

  public async up(queryRunner: QueryRunner): Promise<void> {
    await queryRunner.query(
      `CREATE INDEX IF NOT EXISTS "IDX_postViews_createdAt_postId" ON "postViews" ("createdAt", "postId")`,
    );
    await queryRunner.query(
      `CREATE INDEX IF NOT EXISTS "IDX_userSavedPosts_savedAt_saved" ON "userSavedPosts" ("savedAt", "saved")`,
    );
  }

  public async down(queryRunner: QueryRunner): Promise<void> {
    await queryRunner.query(
      `DROP INDEX IF EXISTS "IDX_userSavedPosts_savedAt_saved"`,
    );
    await queryRunner.query(
      `DROP INDEX IF EXISTS "IDX_postViews_createdAt_postId"`,
    );
  }
}
