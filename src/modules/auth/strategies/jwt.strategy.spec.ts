import { UnauthorizedException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { describe, expect, it, vi } from 'vitest';
import { JwtStrategy } from './jwt.strategy.js';

function createSubject(user: unknown) {
  const config = new ConfigService({
    JWT_SECRET: 'unit-test-secret-with-more-than-32-characters',
    JWT_ISSUER: 'inventix-api',
    JWT_AUDIENCE: 'inventix-frontend',
  });
  const prisma = { usuario: { findFirst: vi.fn().mockResolvedValue(user) } };
  const strategy = new JwtStrategy(config, prisma as never);
  return { strategy, prisma };
}

describe('JwtStrategy.validate', () => {
  it('loads and returns only an active user', async () => {
    const user = { id: 'user-1', correo: 'ana@example.com', nombre: 'Ana' };
    const { strategy, prisma } = createSubject(user);

    await expect(
      strategy.validate({
        sub: 'user-1',
        correo: 'old@example.com',
        nombre: 'Old',
      }),
    ).resolves.toEqual(user);
    expect(prisma.usuario.findFirst).toHaveBeenCalledWith({
      where: { id: 'user-1', deleted_at: null, activo: true },
      select: { id: true, correo: true, nombre: true },
    });
  });

  it('rejects a deleted, inactive, or missing user', async () => {
    const { strategy } = createSubject(null);

    await expect(
      strategy.validate({
        sub: 'missing',
        correo: 'x@example.com',
        nombre: 'X',
      }),
    ).rejects.toBeInstanceOf(UnauthorizedException);
  });
});
