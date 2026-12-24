-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter procedure dbo.Client_lire @ClientId int as
begin
    set nocount on;
    select ClientId, Code, Nom from dbo.Client where ClientId = @ClientId;
end;
GO
exec dbo.Client_lire @ClientId = 42;
GO
