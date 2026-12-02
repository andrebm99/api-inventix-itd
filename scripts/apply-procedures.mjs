import 'dotenv/config';
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import mysql from 'mysql2/promise';

const proceduresDirectory = fileURLToPath(
  new URL('../prisma/procedures', import.meta.url),
);

function parseProcedure(source, filename) {
  const delimiter = source.match(/^\s*DELIMITER\s+(\S+)\s*$/im)?.[1];
  if (!delimiter) {
    throw new Error(`${filename}: no contiene una directiva DELIMITER`);
  }

  const procedureName = source.match(
    /DROP\s+PROCEDURE\s+IF\s+EXISTS\s+`?([\w]+)`?/i,
  )?.[1];
  if (!procedureName) {
    throw new Error(`${filename}: no se pudo identificar el procedimiento`);
  }

  const createStart = source.search(/CREATE\s+PROCEDURE\b/i);
  if (createStart < 0) {
    throw new Error(`${filename}: no contiene CREATE PROCEDURE`);
  }

  let createSql = source
    .slice(createStart)
    .replace(/^\s*DELIMITER\s+\S+\s*$/gim, '')
    .trim();

  const delimiterEnd = createSql.lastIndexOf(delimiter);
  if (delimiterEnd < 0) {
    throw new Error(
      `${filename}: no contiene el delimitador final ${delimiter}`,
    );
  }

  createSql = createSql.slice(0, delimiterEnd).trim();

  return { procedureName, createSql };
}

async function main() {
  if (!process.env.DATABASE_URL) {
    throw new Error('DATABASE_URL no está configurada');
  }

  const files = (await readdir(proceduresDirectory))
    .filter((filename) => filename.endsWith('.sql'))
    .sort((left, right) => left.localeCompare(right));

  if (files.length === 0) {
    throw new Error('No se encontraron procedimientos para instalar');
  }

  const connection = await mysql.createConnection(process.env.DATABASE_URL);

  try {
    const [databaseRows] = await connection.query(
      'SELECT DATABASE() AS database_name, @@collation_database AS database_collation',
    );
    const [collationRows] = await connection.query(
      `SELECT table_collation, COUNT(*) AS table_count
         FROM information_schema.tables
        WHERE table_schema = DATABASE()
          AND table_type = 'BASE TABLE'
          AND table_collation IS NOT NULL
        GROUP BY table_collation
        ORDER BY table_count DESC
        LIMIT 1`,
    );
    const databaseName = databaseRows[0]?.database_name;
    const databaseCollation = databaseRows[0]?.database_collation;
    const tableCollation =
      collationRows[0]?.TABLE_COLLATION ?? collationRows[0]?.table_collation;

    if (!databaseName) {
      throw new Error('DATABASE_URL no selecciona una base de datos');
    }
    if (tableCollation && !/^[a-z0-9_]+$/i.test(tableCollation)) {
      throw new Error(`Cotejamiento de tablas no válido: ${tableCollation}`);
    }
    if (tableCollation && databaseCollation !== tableCollation) {
      await connection.query(
        `ALTER DATABASE ${mysql.escapeId(databaseName)} CHARACTER SET utf8mb4 COLLATE ${tableCollation}`,
      );
      console.log(`✓ Cotejamiento predeterminado: ${tableCollation}`);
    }
    if (tableCollation) {
      await connection.query('SET collation_connection = ?', [tableCollation]);
    }

    for (const filename of files) {
      const source = await readFile(
        join(proceduresDirectory, filename),
        'utf8',
      );
      const { procedureName, createSql } = parseProcedure(source, filename);

      await connection.query(`DROP PROCEDURE IF EXISTS \`${procedureName}\``);
      await connection.query(createSql);
      console.log(`✓ ${procedureName}`);
    }
  } finally {
    await connection.end();
  }

  console.log(`Procedimientos instalados: ${files.length}`);
}

try {
  await main();
} catch (error) {
  console.error('No se pudieron instalar los procedimientos almacenados.');
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
}
