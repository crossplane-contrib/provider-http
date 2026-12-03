/*
Copyright 2020 The Crossplane Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package config

import (
	"time"

	"github.com/crossplane/crossplane-runtime/v2/pkg/controller"
	"github.com/crossplane/crossplane-runtime/v2/pkg/event"
	"github.com/crossplane/crossplane-runtime/v2/pkg/ratelimiter"
	"github.com/crossplane/crossplane-runtime/v2/pkg/reconciler/providerconfig"
	"github.com/crossplane/crossplane-runtime/v2/pkg/resource"
	ctrl "sigs.k8s.io/controller-runtime"

	"github.com/crossplane-contrib/provider-http/apis/namespaced/v1alpha2"
)

// SetupCluster adds a controller that reconciles ClusterProviderConfigs by accounting for
// their current usage.
func SetupCluster(mgr ctrl.Manager, o controller.Options, timeout, pollJitter time.Duration) error {
	name := providerconfig.ControllerName(v1alpha2.ClusterProviderConfigGroupKind)

	// Every MR in this provider is namespaced, so its usage record is always a namespaced
	// ProviderConfigUsage, even when it refers to a ClusterProviderConfig.
	of := resource.ProviderConfigKinds{
		Config:    v1alpha2.ClusterProviderConfigGroupVersionKind,
		Usage:     v1alpha2.ProviderConfigUsageGroupVersionKind,
		UsageList: v1alpha2.ProviderConfigUsageListGroupVersionKind,
	}

	r := providerconfig.NewReconciler(mgr, of,
		providerconfig.WithLogger(o.Logger.WithValues("controller", name)),
		providerconfig.WithRecorder(event.NewAPIRecorder(mgr.GetEventRecorderFor(name))))

	return ctrl.NewControllerManagedBy(mgr).
		Named(name).
		WithOptions(o.ForControllerRuntime()).
		For(&v1alpha2.ClusterProviderConfig{}).
		Watches(&v1alpha2.ProviderConfigUsage{}, &resource.EnqueueRequestForProviderConfig{}).
		Complete(ratelimiter.NewReconciler(name, r, o.GlobalRateLimiter))
}
