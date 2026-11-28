import { Module } from '@nestjs/common';
import { CierresController } from './cierres.controller.js';
import { ReportsController } from './reports.controller.js';
import { ReportsService } from './reports.service.js';

@Module({
  controllers: [ReportsController, CierresController],
  providers: [ReportsService],
  exports: [ReportsService],
})
export class ReportsModule {}
