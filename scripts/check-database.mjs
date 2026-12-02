import 'dotenv/config';
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import mysql from 'mysql2/promise';

const proceduresDirectory = fileURLToPath(
  new URL('../prisma/procedures', import.meta.url),
);
const requiredTables = ['detalle_orden_compra', 'orden_compra'];

async function main() {
  if (!process.env.DATABASE_URL) {
    throw new Error('DATABASE_URL no está configurada');
  }

  const procedureFiles = (await readdir(proceduresDirectory)).filter(
    (filename) => filename.endsWith('.sql'),
  );
  const requiredProcedures = [];

  for (const filename of procedureFiles) {
    const source = await readFile(join(proceduresDirectory, filename), 'utf8');
    const procedureName = source.match(
      /DROP\s+PROCEDURE\s+IF\s+EXISTS\s+`?([\w]+)`?/i,
    )?.[1];

    if (!procedureName) {
      throw new Error(`${filename}: no se pudo identificar el procedimiento`);
    }
    requiredProcedures.push(procedureName);
  }

  const connection = await mysql.createConnection(process.env.DATABASE_URL);

  try {
    const [tableRows] = await connection.query(
      'SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name IN (?)',
      [requiredTables],
    );
    const [procedureRows] = await connection.query(
      "SELECT routine_name FROM information_schema.routines WHERE routine_schema = DATABASE() AND routine_type = 'PROCEDURE'",
    );
    const [collationRows] = await connection.query(
      `SELECT @@collation_database AS database_collation, table_collation, COUNT(*) AS table_count
         FROM information_schema.tables
        WHERE table_schema = DATABASE()
          AND table_type = 'BASE TABLE'
          AND table_collation IS NOT NULL
        GROUP BY table_collation
        ORDER BY table_count DESC
        LIMIT 1`,
    );

    const existingTables = new Set(
      tableRows.map((row) => row.TABLE_NAME ?? row.table_name),
    );
    const existingProcedures = new Set(
      procedureRows.map((row) => row.ROUTINE_NAME ?? row.routine_name),
    );
    const missingTables = requiredTables.filter(
      (name) => !existingTables.has(name),
    );
    const missingProcedures = requiredProcedures.filter(
      (name) => !existingProcedures.has(name),
    );
    const databaseCollation = collationRows[0]?.database_collation;
    const tableCollation =
      collationRows[0]?.TABLE_COLLATION ?? collationRows[0]?.table_collation;

    if (
      missingTables.length ||
      missingProcedures.length ||
      databaseCollation !== tableCollation
    ) {
      throw new Error(
        [
          missingTables.length
            ? `Tablas faltantes: ${missingTables.join(', ')}`
            : null,
          missingProcedures.length
            ? `Procedimientos faltantes: ${missingProcedures.join(', ')}`
            : null,
          databaseCollation !== tableCollation
            ? `Cotejamiento inconsistente: base ${databaseCollation}, tablas ${tableCollation}`
            : null,
        ]
          .filter(Boolean)
          .join('\n'),
      );
    }

    console.log(`✓ Tablas de órdenes verificadas: ${requiredTables.length}`);
    console.log(`✓ Procedimientos verificados: ${requiredProcedures.length}`);
    console.log(`✓ Cotejamiento verificado: ${databaseCollation}`);

    const [businessRows] = await connection.query(
      'SELECT id FROM negocio WHERE activo = 1 ORDER BY created_at ASC LIMIT 1',
    );
    const businessId = businessRows[0]?.id;

    if (businessId) {
      await connection.query(
        'CALL sp_listar_productos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [businessId, null, null, null, 'TODOS', 'TODOS', 1, 'NOMBRE_ASC', 1, 0],
      );
      await connection.query(
        'CALL sp_listar_movimientos(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          businessId,
          null,
          null,
          'TODOS',
          'TODOS',
          null,
          null,
          null,
          null,
          null,
          'FECHA_DESC',
          1,
          0,
        ],
      );
      await connection.query('CALL sp_listar_lotes(?, ?, ?, ?, ?, ?, ?, ?)', [
        businessId,
        null,
        null,
        'TODOS',
        null,
        'FEFO_ASC',
        1,
        0,
      ]);
      await connection.query(
        'CALL sp_consultar_pronostico_demanda(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [businessId, null, 30, 60, null, 'TODOS', null, 'QUIEBRE_ASC', 1, 0],
      );
      console.log('✓ Consultas críticas ejecutadas: 4');
    } else {
      console.log(
        'ℹ No hay un negocio activo; se omitieron las consultas de prueba',
      );
    }
  } finally {
    await connection.end();
  }
}

try {
  await main();
} catch (error) {
  console.error('La base de datos no está completamente sincronizada.');
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
}
