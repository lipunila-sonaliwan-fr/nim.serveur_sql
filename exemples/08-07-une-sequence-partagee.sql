-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop sequence if exists dbo.NumBon;
create sequence dbo.NumBon as bigint start with 1000 increment by 1 cache 50;
GO
select next value for dbo.NumBon as Premier;
select next value for dbo.NumBon as Second;
GO
