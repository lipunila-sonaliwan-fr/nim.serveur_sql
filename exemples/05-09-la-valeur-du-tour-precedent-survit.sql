-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @a int = 7, @b int = 7;
select @a = ClientId from dbo.Client where ClientId = -1;
set @b = (select ClientId from dbo.Client where ClientId = -1);
select @a as AvecSelect, @b as AvecSet;
GO
