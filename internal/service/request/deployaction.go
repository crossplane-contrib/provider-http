package request

import (
	"github.com/crossplane-contrib/provider-http/apis/common"
	datapatcher "github.com/crossplane-contrib/provider-http/internal/data-patcher"
	"github.com/crossplane-contrib/provider-http/internal/service"
	"github.com/crossplane-contrib/provider-http/internal/service/request/requestgen"
	"github.com/crossplane-contrib/provider-http/internal/service/request/requestmapping"
	"github.com/crossplane-contrib/provider-http/internal/service/request/statushandler"
	"github.com/crossplane-contrib/provider-http/internal/utils"
	"github.com/crossplane/crossplane-runtime/v2/pkg/meta"
	"github.com/pkg/errors"
)

const errHTTPErrorStatus = "%s request got HTTP status %d"

// DeployAction executes the action based on the given Request resource and Mapping configuration.
func DeployAction(svcCtx *service.ServiceContext, crCtx *service.RequestCRContext, action string) error {
	spec := crCtx.Spec()
	mapping, err := requestmapping.GetMapping(spec, action, svcCtx.Logger)
	if err != nil {
		svcCtx.Logger.Info(err.Error())
		return nil
	}

	requestDetails, err := requestgen.GenerateValidRequestDetails(svcCtx, crCtx, mapping)
	if err != nil {
		return err
	}

	details, sendErr := svcCtx.HTTP.SendRequest(svcCtx.Ctx, requestmapping.GetEffectiveMethod(mapping), requestDetails.Url, requestDetails.Body, requestDetails.Headers, svcCtx.TLSConfigData)

	// Skip secret injection during deletion to avoid cross-namespace owner reference issues
	if !meta.WasDeleted(crCtx.GetCR()) {
		// Apply response data to secrets and update CR status
		secretConfigs := spec.GetSecretInjectionConfigs()
		datapatcher.ApplyResponseDataToSecrets(svcCtx.Ctx, svcCtx.LocalKube, svcCtx.Logger, &details.HttpResponse, secretConfigs, crCtx.GetCR())
	} else {
		svcCtx.Logger.Debug("Request is being deleted, skipping secret injection")
	}

	statusHandler, err := statushandler.NewStatusHandler(svcCtx, crCtx, details, sendErr)
	if err != nil {
		return err
	}

	if err := statusHandler.SetRequestStatus(); err != nil {
		return err
	}

	// An HTTP error on CREATE or UPDATE is a failed action, not a success: the
	// status handler only counts it in status.failed. Returning nil would make
	// the managed reconciler wait out the creation grace period (CREATE) or the
	// poll interval (UPDATE) before trying again, instead of retrying with its
	// error backoff. REMOVE is left as is: a reported deletion is requeued at
	// once and observed again, so it is not delayed.
	if (action == common.ActionCreate || action == common.ActionUpdate) &&
		utils.IsHTTPError(details.HttpResponse.StatusCode, spec.GetAllowedStatusCodes()) {
		return errors.Errorf(errHTTPErrorStatus, action, details.HttpResponse.StatusCode)
	}

	return nil
}
